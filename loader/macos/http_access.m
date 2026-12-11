#include "http_access.h"
#include "../../sdk/include/extension_network.h"
#include <arpa/inet.h>
#include <stdatomic.h>

static atomic_uint accessMask = LOADER_HTTP_LOCAL | LOADER_HTTP_ONLINE;
void loader_extension_http_permissions(BOOL local, BOOL online) {
    accessMask = (local ? LOADER_HTTP_LOCAL : 0) | (online ? LOADER_HTTP_ONLINE : 0);
}
BOOL loader_extension_http_allowed(NSString *hostname) {
    if (!hostname.length) return NO;
    NSString *host = hostname.lowercaseString;
    struct in_addr v4;
    BOOL loopback4 = inet_pton(AF_INET, host.UTF8String, &v4) == 1 && (ntohl(v4.s_addr) >> 24) == 127;
    BOOL local = [host isEqual:@"localhost"] || [host hasSuffix:@".localhost"] || loopback4 ||
                 [host isEqual:@"::1"] || [host isEqual:@"[::1]"];
    unsigned scope = local ? LOADER_HTTP_LOCAL : LOADER_HTTP_ONLINE;
    return (accessMask & loader_http_launch_permissions() & scope) != 0;
}
