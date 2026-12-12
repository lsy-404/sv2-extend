#import "plugin_manager.h"
#include "build/script_bundle.h"
#include "startup_policy.h"
#include <sys/stat.h>
#include <unistd.h>

extern void loader_plugin_ui_set_module_version(NSString *, NSString *);
static NSMutableData *javascript;
const char *loader_javascript_module(void) {
    return javascript ? javascript.bytes : bundledJS;
}

static BOOL owned(NSString *path, BOOL directory) {
    struct stat st;
    if (lstat(path.fileSystemRepresentation, &st) || st.st_uid != getuid() ||
        ![path isEqual:path.stringByResolvingSymlinksInPath]) return NO;
    return directory ? S_ISDIR(st.st_mode) : S_ISREG(st.st_mode) && st.st_nlink == 1;
}

static BOOL publish(NSString *root, NSString *relative, NSData *source) {
    NSString *target = [root stringByAppendingPathComponent:relative];
    if (!owned(target.stringByDeletingLastPathComponent, YES)) return NO;
    NSFileManager *fm = NSFileManager.defaultManager;
    if ([fm fileExistsAtPath:target]) {
        if (!owned(target, NO)) return NO;
        if ([[NSData dataWithContentsOfFile:target] isEqual:source]) return YES;
    }
    if (loader_acquire_profile_exclusive("opensv2.loader.plugin-manager","script-modules") != LOADER_OK) return NO;
    @try {
        if ([fm fileExistsAtPath:target]) {
            NSString *base = [root stringByAppendingPathComponent:@"backups"];
            if (![fm createDirectoryAtPath:base withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions:@0700} error:NULL] || !owned(base,YES)) return NO;
            NSString *backup = [base stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
            if (![fm createDirectoryAtPath:backup withIntermediateDirectories:NO attributes:@{NSFilePosixPermissions:@0700} error:NULL] ||
                ![fm copyItemAtPath:target toPath:[backup stringByAppendingPathComponent:target.lastPathComponent] error:NULL]) return NO;
        }
        return [source writeToFile:target options:NSDataWritingAtomic error:NULL] &&
            [fm setAttributes:@{NSFilePosixPermissions:@0600} ofItemAtPath:target error:NULL];
    } @finally {
        loader_release_profile_exclusive("opensv2.loader.plugin-manager","script-modules");
    }
}

void loader_activate_script_modules(void) {
    const char *raw = getenv("OPEN_SV2_LOADER_DATA_DIR");
    if (!raw || !owned(@(raw),YES)) return;
    for (NSString *identifier in @[@"opensv2.lua-extend", @"opensv2.javascript-extend"]) {
        BOOL lua = [identifier isEqual:@"opensv2.lua-extend"];
        NSDictionary *module = loader_script_module(identifier);
        NSString *path = lua ? @"plugins/lua-extend/lua/sv2_extend.lua" : @"plugins/javascript-extend/js/sv2_extend.js";
        NSData *source = module[@"source"] ?: (lua ? [NSData dataWithBytes:bundledLua length:sizeof bundledLua-1] :
                                                    [NSData dataWithBytes:bundledJS length:sizeof bundledJS-1]);
        if (!publish(@(raw),path,source)) {
            fprintf(stderr,"SCRIPT_MODULE id=%s publish-failed\n",identifier.UTF8String);
            continue;
        }
        if (!module) continue;
        if (!lua) {
            javascript = [source mutableCopy];
            [javascript appendBytes:"" length:1];
        }
        loader_plugin_ui_set_module_version(identifier,module[@"version"]);
        fprintf(stderr,"SCRIPT_MODULE id=%s version=%s active\n",identifier.UTF8String,[module[@"version"] UTF8String]);
    }
}
