#pragma once
#include "script_http.h"

namespace remote_render {
using nlohmann::json;
using Post = bool (*)(std::function<void()>);
inline Post post;
inline const loader_api_v1 *api;
inline constexpr const char *id = "opensv2.remote-render";
inline std::string server = "http://127.0.0.1:8790", token, voice;
inline std::string connection = "未连接", progress, mix;
inline json voices = json::array();
inline uint64_t generation = 0;
inline bool loading = false, running = false, start_pending = false, stopping = false;
inline uint64_t export_serial = 0, stop_serial = 0;

inline json panel() {
    auto choices = json::array();
    for (const auto &item : voices) choices.push_back(item["id"]);
    if (choices.empty()) choices.push_back("未连接");
    json fields = json::array({
        {{"key","server"},{"title","服务端地址"},{"type","text"},{"default","http://127.0.0.1:8790"}},
        {{"key","token"},{"title","访问令牌（可选）"},{"type","text"},{"default",""}},
        {{"key","voice"},{"title","声库"},{"type","choice"},{"choices",choices},{"default",choices.front()}}
    });
    json rows = json::array({{{"type","label"},{"text",connection}}});
    if (!loading && !running) rows.push_back({{"type","button"},{"id","connect"},{"text","连接并刷新声库"}});
    if (!voices.empty() && !running) rows.push_back({{"type","button"},{"id","start"},{"text","开始同步"}});
    if (running && !stopping) {
        rows.push_back({{"type","button"},{"id","stop"},{"text","停止同步"}});
        if (!start_pending) rows.push_back({{"type","button"},{"id","export"},{"text","另存带混音的工程副本"}});
    }
    if (!voices.empty() && !loading) rows.push_back({{"type","button"},{"id","disconnect"},{"text","断开连接"}});
    if (!progress.empty()) rows.push_back({{"type","label"},{"text",progress}});
    if (!mix.empty()) rows.push_back({{"type","label"},{"text",mix}});
    return {{"status",connection},{"settings",fields},{"sidebar",{{"title","Remote Render"},{"rows",rows}}}};
}

inline void refresh() {
    auto state = panel().dump();
    api->update_plugin_ui(id, state.c_str(), &generation);
}

inline void received(uint64_t ticket, const json &reply) {
    if (ticket != generation) return;
    loading = false;
    voices.clear();
    connection = "无法连接渲染服务";
    if (reply.value("ok",false)) {
        const auto &result = reply.at("result");
        if (result.value("status",0) == 401) connection = "令牌无效";
        if (result.value("status",0) == 200) {
            auto info = json::parse(result.value("body",""), nullptr, false);
            if (info.is_object() && info.contains("voices") && info["voices"].is_array()) {
                for (const auto &entry : info["voices"]) {
                    if (!entry.is_object() || !entry.contains("id") || !entry["id"].is_string()) continue;
                    const auto &name = entry["id"].get_ref<const std::string&>();
                    if (name.empty() || name.size() > 256 || name.find_first_of("\r\n") != std::string::npos) continue;
                    json item{{"id",name}};
                    if (entry.contains("language") && entry["language"].is_string()) item["language"] = entry["language"];
                    voices.push_back(std::move(item));
                    if (voices.size() == 32) break;
                }
            }
            connection = voices.empty() ? "没有可用声库" : "已连接，" + std::to_string(voices.size()) + " 个声库";
        }
    }
    refresh();
}

inline void connect() {
    auto job = std::make_shared<script_http::Transfer>();
    json options{{"url", server + "/v1/info"}};
    if (!token.empty()) options["headers"] = {{"Authorization","Bearer " + token}};
    auto &request = job->request;
    if (server.find('?') != std::string::npos || !script_http::parse(options,false,request)) connection = "地址或令牌无效";
    else if (!token.empty() && !request.secure && !script_http::local_host(request.host)) connection = "外部令牌连接需要 HTTPS";
    else if (!script_http::permitted(request)) connection = "Extend 已禁止此网络请求";
    else {
        auto ticket = ++generation;
        loading = script_http::launch(job, [ticket](const json &reply) {
            post([ticket,reply] { received(ticket,reply); });
        });
        connection = loading ? "连接中…" : "请求繁忙";
    }
    refresh();
}

inline void event(const char *body, void *) {
    auto value = json::parse(body,nullptr,false);
    if (!value.is_object()) return;
    if (value.value("kind","") == "settings") {
        const auto &settings = value["settings"];
        auto endpoint = settings.value("server","");
        while (!endpoint.empty() && endpoint.back() == '/') endpoint.pop_back();
        voice = settings.value("voice","");
        if (server == endpoint && token == settings.value("token","")) return;
        ++generation;
        loading = false;
        if (start_pending) { start_pending = false; running = false; }
        else if (running && !stopping) { ++stop_serial; stopping = true; }
        server = std::move(endpoint);
        token = settings.value("token","");
        voices.clear();
        progress.clear();
        mix.clear();
        connection = "未连接";
        refresh();
    } else {
        const auto action = value.value("action","");
        if (action == "connect" && !loading && !running) connect();
        else if (action == "start" && !loading && !running && !voices.empty()) {
            running = true; start_pending = true; stopping = false; progress = "正在启动同步…"; mix.clear(); refresh();
        } else if (action == "stop" && running && !stopping) {
            if (start_pending) { start_pending = false; running = false; progress = "同步已停止"; }
            else { ++stop_serial; stopping = true; progress = "正在停止同步…"; }
            refresh();
        } else if (action == "export" && running && !stopping && !start_pending) {
            ++export_serial; mix = "正在准备工程副本…"; refresh();
        } else if (action == "disconnect" && !loading) {
            ++generation; voices.clear(); connection = "未连接";
            if (start_pending) { start_pending = false; running = false; }
            else if (running && !stopping) { ++stop_serial; stopping = true; }
            progress = running ? "正在停止同步…" : ""; mix.clear(); refresh();
        }
    }
}

inline json call(const std::string &method, const json &args) {
    if (method == "remote.config") {
        json config{{"server",server},{"token",token},{"voices",voices},{"running",running},{"exportSerial",export_serial},{"stopSerial",stop_serial}};
        for (const auto &item : voices) if (item["id"] == voice) config["voice"] = item;
        if (!config.contains("voice") && !voices.empty()) config["voice"] = voices.front();
        return script_http::success(config);
    }
    if (method == "remote.take_start") {
        bool start = start_pending; start_pending = false;
        if (start) refresh();
        return script_http::success({{"start",start}});
    }
    if (method == "remote.status" && args.contains("stopped") && !args["stopped"].is_boolean()) return package_network::failure("INVALID_ARGUMENT");
    if (method == "remote.status" && args.value("stopped",false)) {
        if (stopping || progress.empty() || progress == "正在启动同步…") progress = "同步已停止";
        running = false; start_pending = false; stopping = false; refresh();
        return script_http::success(json::object());
    }
    if (method == "remote.status" && args.contains("text") && args["text"].is_string()) {
        auto text = args["text"].get<std::string>();
        if (text.size() > 8192 || (args.contains("mix") && !args["mix"].is_boolean())) return package_network::failure("INVALID_ARGUMENT");
        auto &label = args.value("mix",false) ? mix : progress;
        if (!args.value("mix",false) && !stopping) running = true;
        if (label != text) { label = std::move(text); refresh(); }
        return script_http::success(json::object());
    }
    return package_network::failure("INVALID_ARGUMENT");
}

inline int install(const loader_api_v1 *loader, Post dispatch) {
    api = loader;
    post = dispatch;
    auto descriptor = panel();
    descriptor["id"] = id;
    descriptor["name"] = "Remote Render";
    descriptor["version"] = "1.0";
    return api->register_plugin_ui(descriptor.dump().c_str(), event, &generation);
}
}
