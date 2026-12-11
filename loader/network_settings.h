#pragma once
#include "../sdk/include/extension_network.h"
#include <cstring>

namespace network_settings {
constexpr const char *owner = "opensv2.loader";
constexpr const char *manual_guard = "manual-offline";
enum Access { Local = LOADER_HTTP_LOCAL, Online = LOADER_HTTP_ONLINE };

struct Controls {
    const loader_api_v1 *api = nullptr;
    int (*manual)() = nullptr;
    unsigned permissions = 0, ceiling = Local | Online;
    const char *status = "";
    const char *message = "";
    const char *host_action = "";
    bool available = false;

    void install(const loader_api_v1 *loader, int (*read_guard)()) {
        api = loader;
        manual = read_guard;
        ceiling = loader_http_launch_permissions();
        if (loader_read_http_preferences(api, &permissions) != LOADER_OK)
            message = "无法读取扩展网络权限，已暂停扩展请求。";
        available = (api->capabilities & LOADER_CAP_NETWORK_POLICY_SWITCH) != 0;
    }

    bool allowed(bool local) const { return (permissions & ceiling & (local ? Local : Online)) != 0; }

    bool refresh() {
        if (!available) return false;
        const char *previous = status, *prior_action = host_action;
        loader_network_policy_state_v1 policy{};
        policy.abi_version = LOADER_ABI_V1;
        policy.struct_size = sizeof policy;
        host_action = "";
        if (api->get_host_network_policy(&policy) != LOADER_OK) status = "宿主联网策略不可用";
        else if (policy.pending) status = policy.requested_blocked ? "正在阻止宿主联网…" : "正在恢复宿主联网…";
        else {
            int blocked = manual();
            if (blocked < 0) status = "启动保护无法读取，禁止恢复联网";
            else {
                bool failed = policy.error || policy.requested_blocked != policy.applied_blocked;
                if (failed) status = "宿主联网策略应用失败";
                else if (!policy.applied_blocked) status = "宿主允许联网";
                else status = blocked ? "宿主已阻止联网，重启后保持" : "宿主已阻止联网";
#ifdef _WIN32
                if (failed && !blocked && !policy.requested_blocked && !policy.applied_blocked) {
                    status = "请在安装器中启用或修复宿主联网控制";
                } else
#endif
                if (blocked) host_action = "release";
                else if (policy.applied_blocked || (failed && !policy.requested_blocked)) {
                    loader_startup_network_state_v1 startup{};
                    startup.abi_version = LOADER_ABI_V1;
                    startup.struct_size = sizeof startup;
                    if (api->get_startup_network_policy(&startup) != LOADER_OK || !startup.policy_valid)
                        status = "启动保护无法读取，禁止恢复联网";
                    else if (startup.active_guards) status = "宿主受离线保护，请在相应插件中操作";
                    else host_action = "online";
                } else host_action = "block";
            }
        }
        return std::strcmp(previous, status) || std::strcmp(prior_action, host_action);
    }

    const char *caption() const {
        if (!std::strcmp(host_action, "release")) return "解除手动断网";
        if (!std::strcmp(host_action, "online")) return "恢复宿主联网";
        return "阻止宿主联网并记住";
    }

    void change_host(const char *action) {
        refresh();
        if (!*host_action || std::strcmp(host_action, action)) { message = "网络状态已改变，请重新选择。"; return; }
        if (api->acquire_profile_exclusive(owner, "network") != LOADER_OK) {
            message = "配置正在使用中，联网策略未更改。";
            return;
        }
        bool block = !std::strcmp(action, "block");
        int result = api->set_startup_network_guard(owner, manual_guard, block);
        bool guard_saved = result == LOADER_OK;
        if (guard_saved && !block) {
            loader_startup_network_state_v1 startup{};
            startup.abi_version = LOADER_ABI_V1;
            startup.struct_size = sizeof startup;
            result = api->get_startup_network_policy(&startup);
            if (result == LOADER_OK && !startup.policy_valid) result = LOADER_ERR_POLICY_INVALID;
            if (result == LOADER_OK && startup.active_guards) block = true;
        }
        if (result == LOADER_OK) result = api->set_host_network_blocked(block);
        if (guard_saved && result != LOADER_OK && !std::strcmp(action, "block"))
            api->set_startup_network_guard(owner, manual_guard, 0);
        if (guard_saved && result != LOADER_OK && !std::strcmp(action, "release"))
            api->set_startup_network_guard(owner, manual_guard, 1);
        int released = api->release_profile_exclusive(owner, "network");
        message = result || released ? "操作未完成，请检查宿主联网状态和启动保护。" : "";
        refresh();
    }

    void change_access(unsigned flag, bool enable) {
        if (enable && !(ceiling & flag)) { message = "请先在启动器设置中允许该类请求。"; return; }
        uint8_t next = static_cast<uint8_t>(enable ? permissions | flag : permissions & ~flag);
        if (api->plugin_storage_write_scoped(owner, LOADER_HTTP_PERMISSIONS_KEY, &next, 1) != LOADER_OK) {
            message = "扩展网络权限保存失败。";
            return;
        }
        permissions = next;
        message = "权限已保存，对后续请求生效。";
    }
};
}
