#pragma once
#include <algorithm>
#include <array>
#include <condition_variable>
#include <map>
#include <mutex>
#include <utility>
#include "../../sdk/include/loader_api.h"
#include "package_network.h"

namespace script_http {
using package_network::json;
using package_network::failure;
using package_network::Outbound;
using Clock = std::chrono::steady_clock;
using Permission = bool (*)(bool local);
using RegisterProvider = decltype(loader_api_v1::register_capability_provider);

constexpr auto request_timeout = std::chrono::seconds(8);
constexpr auto record_lifetime = std::chrono::seconds(60);
constexpr size_t max_records = 64;
constexpr size_t max_response = 512 * 1024;
constexpr size_t max_json_body = 1024 * 1024 - 1024;

inline json success(json result) {
    return {{"ok", true}, {"result", std::move(result)}};
}

inline json transport_failure(DWORD error) {
    return failure("HTTP_TRANSPORT_ERROR", {{"transportCode", error}});
}

inline bool local_host(const std::wstring &hostname) {
    return package_network::loopback(package_network::lower(package_network::narrow(hostname)));
}

inline bool valid_header(const std::string &name, const std::wstring &value) {
    constexpr auto token = "!#$%&'*+-.^_`|~0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";
    if (name.empty() || name.find_first_not_of(token) != std::string::npos) return false;
    const auto lower = package_network::lower(name);
    for (const auto *forbidden : {"host", "content-length", "transfer-encoding", "connection",
                                  "expect", "proxy-authorization", "proxy-connection"}) {
        if (lower == forbidden) return false;
    }
    return std::none_of(value.begin(), value.end(), [](wchar_t c) {
        return c < 32 || (c >= 127 && c <= 159);
    });
}

inline bool parse(const json &args, bool get, Outbound &out) {
    if (!args.is_object() || !args.contains("url") || !args["url"].is_string()) return false;
    if (get && args.size() != 1) return false;
    for (auto entry = args.begin(); entry != args.end(); ++entry) {
        if (entry.key() != "url" && entry.key() != "method" &&
            entry.key() != "headers" && entry.key() != "body") return false;
    }
    const auto &text = args["url"].get_ref<const std::string&>();
    if (text.size() > 32768) return false;
    const auto url = package_network::wide(text);
    if (url.empty() || url.size() > 8192 || std::any_of(url.begin(), url.end(), [](wchar_t c) {
        return c <= 32 || c == 127 || c == L'#' || c == L'\\';
    })) return false;

    URL_COMPONENTS parts{};
    parts.dwStructSize = sizeof parts;
    parts.dwHostNameLength = parts.dwUrlPathLength = parts.dwExtraInfoLength = DWORD(-1);
    if (!WinHttpCrackUrl(url.c_str(), static_cast<DWORD>(url.size()), ICU_REJECT_USERPWD, &parts) ||
        !parts.lpszHostName || !parts.dwHostNameLength ||
        (parts.nScheme != INTERNET_SCHEME_HTTP && parts.nScheme != INTERNET_SCHEME_HTTPS)) return false;
    out.host.assign(parts.lpszHostName, parts.dwHostNameLength);
    out.secure = parts.nScheme == INTERNET_SCHEME_HTTPS;
    out.port = parts.nPort;
    out.path = parts.dwUrlPathLength ? std::wstring(parts.lpszUrlPath, parts.dwUrlPathLength) : L"/";
    if (parts.dwExtraInfoLength) out.path.append(parts.lpszExtraInfo, parts.dwExtraInfoLength);

    const auto method = args.value("method", json("GET"));
    if (!method.is_string()) return false;
    const auto &verb = method.get_ref<const std::string&>();
    if (verb != "GET" && verb != "HEAD" && verb != "POST" && verb != "PUT" &&
        verb != "PATCH" && verb != "DELETE" && verb != "OPTIONS") return false;
    out.method = package_network::wide(verb);

    if (args.contains("headers")) {
        const auto &headers = args["headers"];
        if (!headers.is_object() || headers.size() > 32) return false;
        size_t bytes = 0;
        for (auto entry = headers.begin(); entry != headers.end(); ++entry) {
            if (!entry.value().is_string()) return false;
            const auto &value = entry.value().get_ref<const std::string&>();
            bytes += entry.key().size() + value.size();
            if (bytes > 16384) return false;
            auto field = package_network::wide(value);
            if ((!value.empty() && field.empty()) || !valid_header(entry.key(), field)) return false;
            out.headers += package_network::wide(entry.key()) + L": " + field + L"\r\n";
        }
    }
    if (args.contains("body")) {
        if (verb == "GET" || verb == "HEAD" || !args["body"].is_string()) return false;
        const auto &body = args["body"].get_ref<const std::string&>();
        if (body.size() > 65536) return false;
        out.body = body;
    }
    return true;
}

struct Transfer {
    Outbound request;
    Clock::time_point deadline = Clock::now() + request_timeout;
    std::mutex mutex;
    std::condition_variable changed;
    std::array<char, 16384> buffer;
    DWORD notification = 0;
    DWORD length = 0;
    DWORD error = ERROR_SUCCESS;
    bool cancelled = false;
    bool closed = false;
    json response;
};

inline void CALLBACK received(HINTERNET, DWORD_PTR context, DWORD notification, LPVOID data, DWORD length) {
    if (!context || notification == WINHTTP_CALLBACK_STATUS_HANDLE_CREATED) return;
    auto owner = reinterpret_cast<std::shared_ptr<Transfer>*>(context);
    const auto transfer = *owner;
    if (notification == WINHTTP_CALLBACK_STATUS_HANDLE_CLOSING) {
        delete owner;
        {
            std::lock_guard<std::mutex> lock(transfer->mutex);
            transfer->closed = true;
        }
        transfer->changed.notify_one();
        return;
    }
    {
        std::lock_guard<std::mutex> lock(transfer->mutex);
        transfer->notification = notification;
        transfer->length = length;
        if (notification == WINHTTP_CALLBACK_STATUS_REQUEST_ERROR) {
            transfer->error = static_cast<WINHTTP_ASYNC_RESULT*>(data)->dwError;
        }
    }
    transfer->changed.notify_one();
}

struct RequestHandle {
    HINTERNET value = nullptr;
    std::shared_ptr<Transfer> transfer;
    DWORD_PTR context = 0;

    ~RequestHandle() {
        if (value && WinHttpCloseHandle(value) && transfer) {
            // WinHTTP can still access send and receive buffers until the closing notification.
            std::unique_lock<std::mutex> lock(transfer->mutex);
            transfer->changed.wait(lock, [&] { return transfer->closed; });
        }
    }

    bool attach(const std::shared_ptr<Transfer> &job) {
        auto owner = std::make_unique<std::shared_ptr<Transfer>>(job);
        context = reinterpret_cast<DWORD_PTR>(owner.get());
        if (!WinHttpSetOption(value, WINHTTP_OPTION_CONTEXT_VALUE, &context, sizeof context)) return false;
        const DWORD flags = WINHTTP_CALLBACK_FLAG_HANDLES | WINHTTP_CALLBACK_FLAG_SENDREQUEST_COMPLETE |
            WINHTTP_CALLBACK_FLAG_HEADERS_AVAILABLE | WINHTTP_CALLBACK_FLAG_READ_COMPLETE |
            WINHTTP_CALLBACK_FLAG_REQUEST_ERROR;
        if (WinHttpSetStatusCallback(value, received, flags, 0) == WINHTTP_INVALID_STATUS_CALLBACK) return false;
        transfer = job;
        owner.release();
        return true;
    }
};

inline DWORD wait_for(Transfer &job, DWORD expected, DWORD *length = nullptr) {
    std::unique_lock<std::mutex> lock(job.mutex);
    job.changed.wait_until(lock, job.deadline, [&] { return job.cancelled || job.notification; });
    if (job.cancelled) return ERROR_WINHTTP_OPERATION_CANCELLED;
    if (Clock::now() >= job.deadline) return ERROR_WINHTTP_TIMEOUT;
    const auto notification = std::exchange(job.notification, 0);
    if (notification == WINHTTP_CALLBACK_STATUS_REQUEST_ERROR) return job.error;
    if (notification != expected) return ERROR_INVALID_DATA;
    if (length) *length = job.length;
    return ERROR_SUCCESS;
}

inline json receive(const std::shared_ptr<Transfer> &transfer, size_t limit, DWORD &status,
    std::string &body) {
    const int timeout_ms = static_cast<int>(std::chrono::milliseconds(request_timeout).count());
    auto &job = *transfer;
    auto &request = job.request;
    package_network::Handle session, connection;
    RequestHandle call;
    session.value = WinHttpOpen(L"SV2Extend", WINHTTP_ACCESS_TYPE_NO_PROXY,
        WINHTTP_NO_PROXY_NAME, WINHTTP_NO_PROXY_BYPASS, WINHTTP_FLAG_ASYNC);
    if (!session || !WinHttpSetTimeouts(session, timeout_ms, timeout_ms, timeout_ms, timeout_ms))
        return transport_failure(GetLastError());
    connection.value = WinHttpConnect(session, request.host.c_str(), request.port, 0);
    if (!connection) return transport_failure(GetLastError());
    call.value = WinHttpOpenRequest(connection, request.method.c_str(), request.path.c_str(),
        nullptr, WINHTTP_NO_REFERER, WINHTTP_DEFAULT_ACCEPT_TYPES, request.secure ? WINHTTP_FLAG_SECURE : 0);
    if (!call.value) return transport_failure(GetLastError());
    DWORD disabled = WINHTTP_DISABLE_COOKIES | WINHTTP_DISABLE_AUTHENTICATION | WINHTTP_DISABLE_REDIRECTS;
    if (!WinHttpSetOption(call.value, WINHTTP_OPTION_DISABLE_FEATURE, &disabled, sizeof disabled))
        return transport_failure(GetLastError());
    if (request.secure &&
        !WinHttpSetOption(call.value, WINHTTP_OPTION_CLIENT_CERT_CONTEXT, WINHTTP_NO_CLIENT_CERT_CONTEXT, 0))
        return transport_failure(GetLastError());
    if (!request.headers.empty() && !WinHttpAddRequestHeaders(call.value, request.headers.c_str(),
        DWORD(-1), WINHTTP_ADDREQ_FLAG_ADD | WINHTTP_ADDREQ_FLAG_REPLACE)) return transport_failure(GetLastError());
    if (!call.attach(transfer)) return transport_failure(GetLastError());
    {
        std::lock_guard<std::mutex> lock(job.mutex);
        if (job.cancelled) return failure("HTTP_CANCELLED");
        if (Clock::now() >= job.deadline) return transport_failure(ERROR_WINHTTP_TIMEOUT);
    }
    const auto body_size = static_cast<DWORD>(request.body.size());
    if (!WinHttpSendRequest(call.value, WINHTTP_NO_ADDITIONAL_HEADERS, 0,
        body_size ? request.body.data() : WINHTTP_NO_REQUEST_DATA, body_size, body_size,
        call.context)) return transport_failure(GetLastError());
    auto error = wait_for(job, WINHTTP_CALLBACK_STATUS_SENDREQUEST_COMPLETE);
    if (error) return transport_failure(error);
    if (!WinHttpReceiveResponse(call.value, nullptr)) return transport_failure(GetLastError());
    error = wait_for(job, WINHTTP_CALLBACK_STATUS_HEADERS_AVAILABLE);
    if (error) return transport_failure(error);
    DWORD size = sizeof status;
    if (!WinHttpQueryHeaders(call.value, WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER,
        WINHTTP_HEADER_NAME_BY_INDEX, &status, &size, WINHTTP_NO_HEADER_INDEX)) return transport_failure(GetLastError());
    for (;;) {
        if (!WinHttpReadData(call.value, job.buffer.data(), static_cast<DWORD>(job.buffer.size()), nullptr))
            return transport_failure(GetLastError());
        DWORD length = 0;
        error = wait_for(job, WINHTTP_CALLBACK_STATUS_READ_COMPLETE, &length);
        if (error) return transport_failure(error);
        if (!length) break;
        if (body.size() + length > limit) return failure("HTTP_RESPONSE_TOO_LARGE");
        body.append(job.buffer.data(), length);
    }
    return nullptr;
}

inline json perform(const std::shared_ptr<Transfer> &transfer) {
    DWORD status = 0;
    std::string body;
    auto error = receive(transfer, max_response, status, body);
    if (!error.is_null()) return error;
    const auto length = body.size();
    bool utf8 = body.empty() || !package_network::wide(body).empty();
    json payload;
    if (utf8) {
        payload = std::move(body);
        // Preserve large escaped responses within the script bridge's JSON limit.
        if (length > max_json_body / 6 && payload.dump().size() > max_json_body) {
            utf8 = false;
            payload = package_network::base64(payload.get_ref<const std::string&>());
        }
    } else {
        payload = package_network::base64(body);
    }
    return success({{"status", status}, {"body", std::move(payload)},
        {"bodyEncoding", utf8 ? "utf8" : "base64"}, {"byteLength", length}, {"redirectsFollowed", false}});
}

inline std::atomic<size_t> running{0};

inline bool launch(const std::shared_ptr<Transfer> &transfer, package_network::Done complete = {}) {
    if (++running > max_records) {
        --running;
        return false;
    }
    try {
        std::thread([transfer, complete = std::move(complete)] {
            json result;
            try { result = perform(transfer); }
            catch (const std::exception&) { result = transport_failure(ERROR_NOT_ENOUGH_MEMORY); }
            {
                std::lock_guard<std::mutex> lock(transfer->mutex);
                if (transfer->cancelled) result = failure("HTTP_CANCELLED");
                if (!complete) transfer->response = std::move(result);
            }
            --running;
            if (complete) complete(result);
        }).detach();
    } catch (const std::exception&) {
        --running;
        return false;
    }
    return true;
}

struct Record {
    Clock::time_point expires;
    std::shared_ptr<Transfer> transfer;
};

inline std::map<std::string, Record> records;
inline Permission allowed = nullptr;

inline bool permitted(const Outbound &request) {
    return allowed && allowed(local_host(request.host));
}

inline void expire() {
    const auto now = Clock::now();
    for (auto item = records.begin(); item != records.end();) {
        if (item->second.expires > now) {
            ++item;
            continue;
        }
        const auto &transfer = item->second.transfer;
        {
            std::lock_guard<std::mutex> lock(transfer->mutex);
            if (transfer->response.is_null()) transfer->cancelled = true;
        }
        transfer->changed.notify_one();
        item = records.erase(item);
    }
}

inline bool polling_method(const std::string &method) {
    return method == "http.start" || method == "http.status" || method == "http.cancel";
}

inline json call(const std::string &method, const json &args) {
    expire();
    if (method == "http.start") {
        Outbound request;
        if (!parse(args, false, request)) return failure("INVALID_HTTP_REQUEST");
        if (!permitted(request)) return failure("HTTP_ACCESS_DENIED");
        if (records.size() >= max_records) return failure("HTTP_BUSY");
        std::string random(16, '\0');
        if (BCryptGenRandom(nullptr, reinterpret_cast<PUCHAR>(random.data()),
            static_cast<ULONG>(random.size()), BCRYPT_USE_SYSTEM_PREFERRED_RNG) < 0)
            return failure("HTTP_BROKER_UNAVAILABLE");
        auto id = package_network::base64(random);
        auto transfer = std::make_shared<Transfer>();
        transfer->request = std::move(request);
        if (!records.emplace(id, Record{Clock::now() + record_lifetime, transfer}).second)
            return failure("HTTP_BROKER_UNAVAILABLE");
        if (!launch(transfer)) {
            records.erase(id);
            return failure("HTTP_BUSY");
        }
        return success({{"requestId", std::move(id)}});
    }
    if (!args.is_object() || args.size() != 1 || !args.contains("requestId") ||
        !args["requestId"].is_string() || args["requestId"].get_ref<const std::string&>().size() > 64)
        return failure("INVALID_HTTP_REQUEST");
    auto item = records.find(args["requestId"].get_ref<const std::string&>());
    if (item == records.end()) return failure("HTTP_REQUEST_NOT_FOUND");
    auto transfer = item->second.transfer;
    std::lock_guard<std::mutex> lock(transfer->mutex);
    const bool completed = !transfer->response.is_null();
    if (method == "http.cancel") {
        if (!completed) {
            transfer->cancelled = true;
            transfer->changed.notify_one();
        }
        return success({{"cancelRequested", !completed}, {"completed", completed}});
    }
    if (!completed) return success({{"pending", true}});
    auto response = std::move(transfer->response);
    records.erase(item);
    return success({{"pending", false}, {"response", std::move(response)}});
}

inline void invoke(const char *method, const char *arguments, loader_json_completion complete,
    void *context, void *) {
    if (!complete) return;
    const auto reply = [complete, context](const json &value) {
        const auto body = value.dump();
        complete(body.data(), body.size(), context);
    };
    const auto args = json::parse(arguments, nullptr, false);
    if (polling_method(method)) {
        reply(call(method, args));
        return;
    }
    Outbound request;
    if (!parse(args, std::strcmp(method, "http.get") == 0, request)) {
        reply(failure("INVALID_HTTP_REQUEST"));
        return;
    }
    if (!permitted(request)) {
        reply(failure("HTTP_ACCESS_DENIED"));
        return;
    }
    auto transfer = std::make_shared<Transfer>();
    transfer->request = std::move(request);
    if (!launch(transfer, reply)) reply(failure("HTTP_BUSY"));
}

inline int install(RegisterProvider register_provider, Permission policy) {
    allowed = policy;
    return register_provider("loader.http", invoke, nullptr,
        R"({"methods":["http.get","http.request","http.start","http.status","http.cancel"],"transport":"resident-plugin-http","limits":{"responseBytes":524288,"requestTimeoutSeconds":8,"redirects":false},"tlsVerification":true})");
}
}
