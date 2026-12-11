#pragma once
#import <Foundation/Foundation.h>
#ifdef __cplusplus
extern "C" {
#endif
BOOL loader_extension_http_allowed(NSString *host);
void loader_extension_http_permissions(BOOL local, BOOL online);
#ifdef __cplusplus
}
#endif
