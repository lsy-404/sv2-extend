#pragma once
#import <Foundation/Foundation.h>
#include <libproc.h>
#include <unistd.h>

static inline BOOL loader_managed_application(BOOL allowProbe) {
    char executable[PROC_PIDPATHINFO_MAXSIZE] = {0};
    if (proc_pidpath(getpid(), executable, sizeof executable) <= 0) return NO;
    NSString *path = [NSString stringWithUTF8String:executable];
    if (![path hasSuffix:@".app/Contents/MacOS/synthv-studio-original"]) return NO;
    if (allowProbe && [path hasSuffix:@"/SV2 Loader Probe.app/Contents/MacOS/synthv-studio-original"]) return YES;
    const char *root = getenv("OPEN_SV2_LOADER_DATA_DIR");
    if (!root || !*root) return NO;
    NSString *bundle = path.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent;
    NSString *runtimes = [@(root) stringByAppendingPathComponent:@"runtimes"];
    return [bundle.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent isEqual:runtimes] &&
           [[NSBundle.mainBundle objectForInfoDictionaryKey:@"OpenSV2LoaderDataDirectory"] isEqual:@(root)];
}
