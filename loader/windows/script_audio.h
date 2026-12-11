#pragma once
#include "script_http.h"
#include "render_wave.h"
#include "../render_project.h"

namespace script_audio {
namespace fs = std::filesystem;
using package_network::json;
using package_network::failure;
using package_network::Outbound;
using script_http::success;

constexpr size_t download_limit = 8 * 1024 * 1024;
constexpr size_t upload_reply_limit = 65536;
inline fs::path cache_directory, temp_directory;
inline bool (*owned_export)(const fs::path&, const BY_HANDLE_FILE_INFORMATION&) = nullptr;
inline std::atomic<unsigned> workers{0};

inline bool same(const std::wstring &left, const std::wstring &right) {
    return CompareStringOrdinal(left.c_str(), -1, right.c_str(), -1, TRUE) == CSTR_EQUAL;
}

inline bool path_argument(const json &arg, fs::path &path) {
    if (!arg.is_string()) return false;
    const auto &text = arg.get_ref<const std::string&>();
    if (text.empty() || text.size() > 4096 || text.find('\0') != std::string::npos) return false;
    path = fs::u8path(text);
    path.make_preferred();
    const auto root = path.root_name().native();
    if (!path.is_absolute() || path != path.lexically_normal() || root.size() != 2 || root[1] != L':' ||
        !((root[0] >= L'A' && root[0] <= L'Z') || (root[0] >= L'a' && root[0] <= L'z'))) return false;
    for (const auto &part : path.relative_path()) {
        const auto &name = part.native();
        if (name.empty() || name.back() == L'.' || name.back() == L' ' ||
            name.find_first_of(L"<>:\"|?*") != std::wstring::npos ||
            std::any_of(name.begin(), name.end(), [](wchar_t c) { return c < 32; })) return false;
    }
    return true;
}

inline bool wav_argument(const json &arg, fs::path &path) {
    return path_argument(arg, path) && same(path.extension().native(), L".wav");
}

inline bool cache_location(const fs::path &directory) {
    return same(directory.native(), cache_directory.native()) ||
        (same(directory.extension().native(), L".remote-render") && !directory.stem().empty());
}

struct File {
    HANDLE handle = INVALID_HANDLE_VALUE;
    ~File() { close(); }
    void close() {
        if (handle != INVALID_HANDLE_VALUE) CloseHandle(std::exchange(handle, INVALID_HANDLE_VALUE));
    }
    bool attributes(BY_HANDLE_FILE_INFORMATION &info, bool directory) const {
        return handle != INVALID_HANDLE_VALUE && GetFileType(handle) == FILE_TYPE_DISK &&
            GetFileInformationByHandle(handle, &info) && !(info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) &&
            bool(info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) == directory;
    }
};

struct Directories {
    std::vector<HANDLE> handles;
    ~Directories() { for (auto handle : handles) CloseHandle(handle); }
    bool open(const fs::path &path, const fs::path &create_from = {}) {
        auto cursor = path.root_path();
        const auto type = GetDriveTypeW(cursor.c_str());
        if (type != DRIVE_FIXED && type != DRIVE_REMOVABLE && type != DRIVE_RAMDISK) return false;
        bool create = false;
        for (const auto &part : path.relative_path()) {
            cursor /= part;
            if (!create_from.empty() && same(cursor.native(), create_from.native())) create = true;
            File directory;
            const auto access = FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT;
            // Deny directory replacement while child paths are open or published.
            directory.handle = CreateFileW(cursor.c_str(), FILE_LIST_DIRECTORY | FILE_READ_ATTRIBUTES, FILE_SHARE_READ,
                nullptr, OPEN_EXISTING, access, nullptr);
            if (directory.handle == INVALID_HANDLE_VALUE && create &&
                (GetLastError() == ERROR_FILE_NOT_FOUND || GetLastError() == ERROR_PATH_NOT_FOUND)) {
                if (!CreateDirectoryW(cursor.c_str(), nullptr) && GetLastError() != ERROR_ALREADY_EXISTS) return false;
                directory.handle = CreateFileW(cursor.c_str(), FILE_LIST_DIRECTORY | FILE_READ_ATTRIBUTES, FILE_SHARE_READ,
                    nullptr, OPEN_EXISTING, access, nullptr);
            }
            BY_HANDLE_FILE_INFORMATION info{};
            if (!directory.attributes(info, true)) return false;
            handles.push_back(directory.handle);
            directory.handle = INVALID_HANDLE_VALUE;
        }
        return true;
    }
};

inline bool project_exists(const fs::path &directory) {
    auto project = directory;
    project.replace_extension(L".svp");
    File file;
    file.handle = CreateFileW(project.c_str(), FILE_READ_ATTRIBUTES, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
        nullptr, OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT, nullptr);
    BY_HANDLE_FILE_INFORMATION info{};
    return file.attributes(info, false);
}

inline bool open_cache(Directories &handles, const fs::path &directory, bool create) {
    if (same(directory.native(), cache_directory.native()))
        return handles.open(directory, create ? directory.parent_path() : fs::path{});
    Directories parents;
    if (!parents.open(directory.parent_path()) || !project_exists(directory)) return false;
    return handles.open(directory, create ? directory : fs::path{});
}

inline bool valid_name(const std::string &name) {
    constexpr auto letters = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";
    constexpr auto characters = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz._-";
    if (name.empty() || name.size() > 128 || name.find_first_of(letters) != 0 ||
        name.find_first_not_of(characters) != std::string::npos) return false;
    const auto stem = package_network::lower(name.substr(0, name.find('.')));
    if (stem == "con" || stem == "prn" || stem == "aux" || stem == "nul") return false;
    return !(stem.size() == 4 && (stem.compare(0, 3, "com") == 0 || stem.compare(0, 3, "lpt") == 0) &&
        stem[3] >= '1' && stem[3] <= '9');
}

inline bool prepare_request(const json &args, const std::string &verb, Outbound &request) {
    if (!args.contains("url")) return false;
    json options{{"url", args["url"]}, {"method", verb}};
    if (args.contains("headers")) {
        if (!args["headers"].is_object() || args["headers"].size() > 16) return false;
        options["headers"] = args["headers"];
    }
    if (verb != "GET") {
        auto &headers = options["headers"];
        if (headers.is_object()) {
            for (auto entry = headers.begin(); entry != headers.end();) {
                if (package_network::lower(entry.key()) != "content-type") {
                    ++entry;
                    continue;
                }
                if (!entry.value().is_string() ||
                    !script_http::valid_header(entry.key(), package_network::wide(entry.value().get<std::string>())))
                    return false;
                entry = headers.erase(entry);
            }
        }
        headers["Content-Type"] = "audio/wav";
    }
    return script_http::parse(options, false, request);
}

inline json fetch(const fs::path &path, Outbound request, bool permitted) {
    Directories directories;
    if (!open_cache(directories, path.parent_path(), permitted)) {
        return failure(permitted ? "DIRECTORY_UNWRITABLE" : "HTTP_ACCESS_DENIED");
    }
    auto existing = render_wave::cached(path);
    if (existing.value("ok", false)) return existing;
    if (!permitted) return failure("HTTP_ACCESS_DENIED");
    auto transfer = std::make_shared<script_http::Transfer>();
    transfer->request = std::move(request);
    DWORD status = 0;
    std::string bytes;
    auto error = script_http::receive(transfer, download_limit, status, bytes);
    if (!error.is_null()) return error;
    if (status != 200) return failure("HTTP_STATUS", {{"status", status}});
    auto result = render_wave::publish(path, bytes);
    if (!result.value("ok", false) && result["error"]["code"] == "OUTPUT_EXISTS") {
        auto cached = render_wave::cached(path);
        if (cached.value("ok", false)) return cached;
    }
    return result;
}

inline json upload(const std::shared_ptr<File> &file, Outbound request, bool discard) {
    if (!render_wave::read_upload(file->handle, request.body)) return failure("INVALID_AUDIO");
    auto transfer = std::make_shared<script_http::Transfer>();
    transfer->request = std::move(request);
    DWORD status = 0;
    std::string bytes;
    auto error = script_http::receive(transfer, download_limit, status, bytes);
    if (!error.is_null()) return error;
    if (discard && status >= 200 && status < 300) {
        FILE_DISPOSITION_INFO remove{TRUE};
        SetFileInformationByHandle(file->handle, FileDispositionInfo, &remove, sizeof remove);
    }
    file->close();
    if (bytes.size() > upload_reply_limit) bytes.resize(upload_reply_limit);
    if (!bytes.empty() && package_network::wide(bytes).empty()) bytes.clear();
    return success({{"status", status}, {"body", std::move(bytes)}});
}

inline json compose(json args, const fs::path &output) {
    const auto directory = output.parent_path().native();
    for (auto &clip : args["clips"]) {
        fs::path path;
        if (!clip.is_object() || !clip.contains("path") || !wav_argument(clip["path"], path) ||
            !same(directory, path.parent_path().native())) return failure("INVALID_ARGUMENT");
        clip["path"] = (output.parent_path() / path.filename()).u8string();
    }
    if (args.contains("keep")) {
        fs::path keep;
        if (!wav_argument(args["keep"], keep) || !same(directory, keep.parent_path().native()))
            return failure("INVALID_ARGUMENT");
        args["keep"] = (output.parent_path() / keep.filename()).u8string();
    }
    Directories directories;
    if (!open_cache(directories, output.parent_path(), true)) return failure("DIRECTORY_UNWRITABLE");
    args["output"] = output.u8string();
    return render_wave::compose(args);
}

inline void dispatch(std::function<json()> work, const package_network::Done &complete) {
    if (++workers > 4) {
        --workers;
        complete(failure("AUDIO_BUSY"));
        return;
    }
    try {
        std::thread([work = std::move(work), complete] {
            json result;
            try { result = work(); }
            catch (const std::exception&) { result = failure("AUDIO_OPERATION_FAILED"); }
            --workers;
            complete(result);
        }).detach();
    } catch (const std::exception&) {
        --workers;
        complete(failure("AUDIO_BUSY"));
    }
}

inline void invoke(const char *method, const char *arguments, loader_json_completion complete,
    void *context, void *) {
    if (!complete) return;
    const auto reply = [complete, context](const json &result) {
        const auto body = result.dump();
        complete(body.data(), body.size(), context);
    };
    auto args = json::parse(arguments, nullptr, false);
    if (!args.is_object()) return reply(failure("INVALID_ARGUMENT"));

    fs::path path;
    if (std::strcmp(method, "audio.project") == 0)
        return dispatch([args = std::move(args)] { return loader_render_project(args); }, reply);
    if (std::strcmp(method, "audio.compose") == 0) {
        if (!wav_argument(args["output"], path) || !cache_location(path.parent_path()) ||
            !args["clips"].is_array() || args["clips"].size() > 4096) return reply(failure("INVALID_ARGUMENT"));
        return dispatch([args = std::move(args), path]() mutable { return compose(std::move(args), path); }, reply);
    }
    Outbound request;
    if (std::strcmp(method, "audio.fetch") == 0) {
        if (!path_argument(args["directory"], path) || !cache_location(path) || !args["name"].is_string() ||
            !valid_name(args["name"].get_ref<const std::string&>()) ||
            !prepare_request(args, "GET", request)) return reply(failure("INVALID_ARGUMENT"));
        path /= fs::u8path(args["name"].get<std::string>() + ".wav");
        const bool permitted = script_http::permitted(request);
        return dispatch([path, request = std::move(request), permitted]() mutable {
            return fetch(path, std::move(request), permitted);
        }, reply);
    }
    const auto verb = args.value("method", json("PUT"));
    if (std::strcmp(method, "audio.upload") != 0 || !wav_argument(args["path"], path) ||
        !same(path.parent_path().native(), temp_directory.native()) || (verb != "PUT" && verb != "POST") ||
        !prepare_request(args, verb.get<std::string>(), request)) return reply(failure("INVALID_ARGUMENT"));
    if (!script_http::permitted(request)) return reply(failure("HTTP_ACCESS_DENIED"));
    Directories directories;
    if (!directories.open(temp_directory)) return reply(failure("INVALID_AUDIO"));
    auto file = std::make_shared<File>();
    bool discard = args.contains("deleteAfter") && args["deleteAfter"] == true && owned_export;
    if (discard) file->handle = CreateFileW(path.c_str(), GENERIC_READ | DELETE, FILE_SHARE_READ, nullptr,
        OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT, nullptr);
    if (file->handle == INVALID_HANDLE_VALUE) {
        discard = false;
        file->handle = CreateFileW(path.c_str(), GENERIC_READ, FILE_SHARE_READ, nullptr,
            OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT, nullptr);
    }
    BY_HANDLE_FILE_INFORMATION identity{};
    if (!file->attributes(identity, false) || identity.nNumberOfLinks != 1) return reply(failure("INVALID_AUDIO"));
    discard = discard && owned_export(path, identity);
    dispatch([file, request = std::move(request), discard]() mutable {
        return upload(file, std::move(request), discard);
    }, reply);
}

inline int install(script_http::RegisterProvider register_provider, const fs::path &hostDataRoot) {
    if (!hostDataRoot.is_absolute() || !register_provider) return LOADER_ERR_INVALID;
    cache_directory = hostDataRoot.parent_path() / L"plugin-data" / L"remote-render";
    temp_directory = hostDataRoot / L"Temp";
    cache_directory.make_preferred();
    temp_directory.make_preferred();
    return register_provider("loader.audio", invoke, nullptr,
        R"({"methods":["audio.fetch","audio.compose","audio.upload","audio.project"],"formats":["wav"],"limits":{"downloadBytes":8388608,"uploadBytes":16777216,"requestTimeoutSeconds":8}})");
}
}
