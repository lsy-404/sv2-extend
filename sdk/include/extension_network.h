#pragma once
#include "loader_api.h"
#include <stdlib.h>
#include <string.h>

#define LOADER_HTTP_LOCAL 1u
#define LOADER_HTTP_ONLINE 2u
#define LOADER_HTTP_PERMISSIONS_KEY "extension-http"

static inline unsigned loader_http_launch_permissions(void) {
    unsigned mask = LOADER_HTTP_LOCAL | LOADER_HTTP_ONLINE;
#ifdef __APPLE__
    const char *local = getenv("OPEN_SV2_SCRIPT_HTTP_LOCAL");
    const char *online = getenv("OPEN_SV2_SCRIPT_HTTP_ONLINE");
    if (local && !strcmp(local, "0")) mask &= ~LOADER_HTTP_LOCAL;
    if (online && !strcmp(online, "0")) mask &= ~LOADER_HTTP_ONLINE;
#endif
    return mask;
}

/* Check before each request. Missing preferences use the launch permissions. */
static inline int loader_read_http_preferences(const loader_api_v1 *api, unsigned *mask) {
    if (!mask) return LOADER_ERR_INVALID;
    *mask = 0;
    if (!api || api->abi_version != LOADER_ABI_V1 ||
        api->struct_size < offsetof(loader_api_v1, plugin_storage_read_scoped) + sizeof api->plugin_storage_read_scoped ||
        !(api->capabilities & LOADER_CAP_EXTENSION_HTTP_POLICY) || !api->plugin_storage_read_scoped)
        return LOADER_ERR_NOT_SUPPORTED;
    uint8_t value = 0;
    size_t length = 1;
    int result = api->plugin_storage_read_scoped("opensv2.loader", LOADER_HTTP_PERMISSIONS_KEY, &value, &length);
    if (result == LOADER_ERR_NOT_FOUND) value = LOADER_HTTP_LOCAL | LOADER_HTTP_ONLINE;
    else if (result != LOADER_OK) return result;
    else if (length != 1 || value > (LOADER_HTTP_LOCAL | LOADER_HTTP_ONLINE)) return LOADER_ERR_POLICY_INVALID;
    *mask = value;
    return LOADER_OK;
}

static inline int loader_read_http_permissions(const loader_api_v1 *api, unsigned *mask) {
    int result = loader_read_http_preferences(api, mask);
    if (result == LOADER_OK) *mask &= loader_http_launch_permissions();
    return result;
}
