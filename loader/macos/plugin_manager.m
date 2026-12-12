#import <Foundation/Foundation.h>
#include "plugin_manager.h"
#include "startup_policy.h"
#include "../../sdk/include/extend_platform.h"
#include "resident_http.h"
#include <CommonCrypto/CommonDigest.h>
#include "archive_reader_abi.h"
#include <sys/stat.h>
#include <fcntl.h>
#include <unistd.h>
#include <mach-o/loader.h>
#include <mach-o/fat.h>
#include <arpa/inet.h>
static uint64_t managerGeneration=1;
static NSString *managerMessage,*managerError;
static BOOL managerBusy;
static NSMutableDictionary *availableUpdates;
static NSDictionary *failure(NSString *code){return @{@"ok":@NO,@"error":@{@"code":code}};}
static NSDictionary *success(id value){return @{@"ok":@YES,@"result":value?:@{}};}
static BOOL identifier(id s){return [s isKindOfClass:NSString.class]&&[s length]<=96&&[s rangeOfString:@"^[A-Za-z][A-Za-z0-9_.-]*$" options:NSRegularExpressionSearch].location!=NSNotFound;}
static BOOL ordinary(NSString *path,BOOL directory){struct stat s;return lstat(path.fileSystemRepresentation,&s)==0&&s.st_uid==getuid()&&(directory?S_ISDIR(s.st_mode):(S_ISREG(s.st_mode)&&s.st_nlink==1));}
static NSString *root(void){const char *raw=getenv("OPEN_SV2_LOADER_DATA_DIR");if(!raw)return nil;NSString *p=@(raw);return p.isAbsolutePath&&[p isEqual:p.stringByResolvingSymlinksInPath]&&ordinary(p,YES)?p:nil;}
static NSString *folder(NSString *name){NSString *base=root();if(!base)return nil;NSString *p=[base stringByAppendingPathComponent:name];if(![NSFileManager.defaultManager fileExistsAtPath:p]&&mkdir(p.fileSystemRepresentation,0700))return nil;struct stat st;if(!ordinary(p,YES)||![p isEqual:p.stringByResolvingSymlinksInPath]||lstat(p.fileSystemRepresentation,&st)||(st.st_mode&0022))return nil;
 // Earlier launchers created plugins/ as 0755. Tighten an owned, non-writable
 // legacy directory; never adopt a symlink or a group/world-writable directory.
 if((st.st_mode&0077)&&chmod(p.fileSystemRepresentation,0700))return nil;return p;}
static NSString *digest(NSData *data){unsigned char bytes[32];CC_SHA256(data.bytes,(CC_LONG)data.length,bytes);char text[65];for(unsigned i=0;i<32;i++)snprintf(text+2*i,3,"%02x",bytes[i]);return @(text);}
static BOOL saveJSON(NSDictionary *value,NSString *path){NSData *data=[NSJSONSerialization dataWithJSONObject:value options:NSJSONWritingSortedKeys error:NULL];if(!data||![data writeToFile:path options:NSDataWritingAtomic error:NULL])return NO;return chmod(path.fileSystemRepresentation,0600)==0;}
static NSDictionary *readJSON(NSString *path){struct stat st;if(!ordinary(path,NO)||lstat(path.fileSystemRepresentation,&st)||st.st_size>65536)return nil;NSData *d=[NSData dataWithContentsOfFile:path];id value=d?[NSJSONSerialization JSONObjectWithData:d options:0 error:NULL]:nil;return [value isKindOfClass:NSDictionary.class]?value:nil;}
static BOOL relative(NSString *name){if(![name isKindOfClass:NSString.class]||!name.length||name.length>512||name.isAbsolutePath||[name containsString:@"\\"]||[name containsString:@"\0"])return NO;for(NSString *part in name.pathComponents)if(!part.length||[part isEqual:@"."]||[part isEqual:@".."])return NO;return YES;}
static NSArray *version(id raw){if(![raw isKindOfClass:NSString.class]||[raw length]>64||[raw rangeOfString:@"^[0-9]+(\\.[0-9]+){0,2}$" options:NSRegularExpressionSearch].location==NSNotFound)return nil;NSMutableArray *v=[NSMutableArray array];for(NSString *part in [raw componentsSeparatedByString:@"."]){unsigned long long n=strtoull(part.UTF8String,NULL,10);if(n>INT32_MAX)return nil;[v addObject:@(n)];}while(v.count<3)[v addObject:@0];return v;}
static NSComparisonResult compare(id a,id b){NSArray *x=version(a),*y=version(b);for(unsigned i=0;i<3;i++){NSComparisonResult c=[x[i] compare:y[i]];if(c!=NSOrderedSame)return c;}return NSOrderedSame;}
static BOOL sourceURL(id raw){if(![raw isKindOfClass:NSString.class]||[raw length]>2048)return NO;NSURL *u=[NSURL URLWithString:raw];if(!u.host.length||u.user||u.password||u.fragment)return NO;if([u.scheme isEqual:@"https"])return YES;return getenv("OPEN_SV2_ALLOW_LOCAL_PLUGIN_SOURCE")&&[u.scheme isEqual:@"http"]&&[@[@"127.0.0.1",@"localhost",@"::1"] containsObject:u.host];}
static BOOL builtIn(NSString *id){return [id isEqual:@"opensv2.mcp"];}
static BOOL nativeDylib(NSString *path){NSData *d=[NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:NULL];if(d.length<sizeof(struct mach_header_64)||d.length>64*1024*1024)return NO;const uint8_t *bytes=d.bytes;uint32_t magic;memcpy(&magic,bytes,4);size_t offset=0,length=d.length;
#if defined(__arm64__)
 const cpu_type_t cpu=CPU_TYPE_ARM64;
#else
 const cpu_type_t cpu=CPU_TYPE_X86_64;
#endif
 if(magic==FAT_CIGAM){if(d.length<sizeof(struct fat_header))return NO;struct fat_header h;memcpy(&h,bytes,sizeof h);uint32_t count=ntohl(h.nfat_arch);if(count>16||sizeof h+(size_t)count*sizeof(struct fat_arch)>d.length)return NO;BOOL found=NO;for(uint32_t i=0;i<count;i++){struct fat_arch a;memcpy(&a,bytes+sizeof h+i*sizeof a,sizeof a);if((cpu_type_t)ntohl(a.cputype)==cpu){offset=ntohl(a.offset);length=ntohl(a.size);found=YES;break;}}if(!found||offset>d.length||length>d.length-offset)return NO;}
 else if(magic!=MH_MAGIC_64)return NO;if(length<sizeof(struct mach_header_64))return NO;struct mach_header_64 header;memcpy(&header,bytes+offset,sizeof header);return header.magic==MH_MAGIC_64&&header.cputype==cpu&&header.filetype==MH_DYLIB&&header.ncmds>0&&header.sizeofcmds<=length-sizeof header;
}
static BOOL scriptID(NSString *identifier){return [@[@"opensv2.lua-extend",@"opensv2.javascript-extend"] containsObject:identifier];}
static NSData *scriptSource(NSString *package,NSDictionary *m){
 BOOL lua=[m[@"id"] isEqual:@"opensv2.lua-extend"];
 NSString *module=lua?@"lua/sv2_extend.lua":@"sv2_extend.js";
 if(!scriptID(m[@"id"])||![m[@"name"] isEqual:(lua?@"Lua Extend":@"JS Extend")]||![m[@"scriptModule"] isEqual:module])return nil;
 NSSet *keys=[NSSet setWithArray:@[@"schema",@"loaderAPI",@"id",@"name",@"scriptModule",@"version",@"requires",@"enabled",@"updateURL"]];
 for(id key in m)if(![keys containsObject:key])return nil;
 if(m.count<8||![m[@"schema"] isEqual:@1]||CFGetTypeID((__bridge CFTypeRef)m[@"schema"])==CFBooleanGetTypeID()||![m[@"loaderAPI"] isEqual:@1]||CFGetTypeID((__bridge CFTypeRef)m[@"loaderAPI"])==CFBooleanGetTypeID()||!version(m[@"version"])||!m[@"enabled"]||CFGetTypeID((__bridge CFTypeRef)m[@"enabled"])!=CFBooleanGetTypeID())return nil;
 if(![m[@"requires"] isKindOfClass:NSDictionary.class]||[m[@"requires"] count]!=1||![m[@"requires"][@"loader"] isEqual:@">=0.13.2"]||(m[@"updateURL"]&&!sourceURL(m[@"updateURL"])))return nil;
 if(!ordinary(package,YES)||![package isEqual:package.stringByResolvingSymlinksInPath])return nil;
 NSArray *entries=[NSFileManager.defaultManager contentsOfDirectoryAtPath:package error:NULL];if(!entries)return nil;
 NSSet *allowed=[NSSet setWithArray:lua?@[@"plugin.json",@"lua",@"LICENSE.txt"]:@[@"plugin.json",@"sv2_extend.js",@"LICENSE.txt"]];
 for(NSString *entry in entries){if(![allowed containsObject:entry])return nil;NSString *path=[package stringByAppendingPathComponent:entry];if(!ordinary(path,lua&&[entry isEqual:@"lua"]))return nil;}
 if(lua){NSString *dir=[package stringByAppendingPathComponent:@"lua"];if(!ordinary(dir,YES)||![dir isEqual:dir.stringByResolvingSymlinksInPath]||![[NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:NULL] isEqual:@[@"sv2_extend.lua"]])return nil;}
 NSString *path=[package stringByAppendingPathComponent:module];struct stat st;if(!ordinary(path,NO)||lstat(path.fileSystemRepresentation,&st)||st.st_size<=0||st.st_size>1024*1024||![path isEqual:path.stringByResolvingSymlinksInPath])return nil;
 NSData *data=[NSData dataWithContentsOfFile:path];if(!data||data.length!=(NSUInteger)st.st_size||memchr(data.bytes,0,data.length)||![[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding])return nil;
 if(!lua){const unsigned char *bytes=data.bytes;for(NSUInteger i=0;i<data.length;i++)if(bytes[i]>127)return nil;}
 return data;
}
static NSDictionary *manifest(NSString *package){NSDictionary *m=readJSON([package stringByAppendingPathComponent:@"plugin.json"]);if(scriptID(m[@"id"])||m[@"scriptModule"])return scriptSource(package,m)?m:nil;if(m[@"nativeLibraries"]){id libraries=m[@"nativeLibraries"];id selected=[libraries isKindOfClass:NSDictionary.class]?libraries[@(loader_platform_key())]:nil;if(!selected)return nil;NSMutableDictionary *chosen=[m mutableCopy];chosen[@"nativeLibrary"]=selected;m=chosen;}if(!m||![m[@"schema"] isEqual:@1]||CFGetTypeID((__bridge CFTypeRef)m[@"schema"])==CFBooleanGetTypeID()||!identifier(m[@"id"])||![m[@"name"] isKindOfClass:NSString.class]||![m[@"name"] length]||[m[@"name"] length]>128||!version(m[@"version"])||!relative(m[@"nativeLibrary"])||![[m[@"nativeLibrary"] pathExtension] isEqual:@"dylib"])return nil;
 if(m[@"enabled"]&&CFGetTypeID((__bridge CFTypeRef)m[@"enabled"])!=CFBooleanGetTypeID())return nil;
 id bootstrap=m[@"bootstrap"];if(bootstrap){if(![bootstrap isKindOfClass:NSDictionary.class]||![bootstrap[@"abi"] isEqual:@1]||CFGetTypeID((__bridge CFTypeRef)bootstrap[@"abi"])==CFBooleanGetTypeID()||![bootstrap[@"guardOwners"] isKindOfClass:NSArray.class]||[bootstrap[@"guardOwners"] count]>16)return nil;NSMutableSet *owners=[NSMutableSet set];for(id owner in bootstrap[@"guardOwners"]){if(!identifier(owner)||[owners containsObject:owner])return nil;[owners addObject:owner];}}

 if(m[@"loaderAPI"]&&(![m[@"loaderAPI"] isEqual:@1]||CFGetTypeID((__bridge CFTypeRef)m[@"loaderAPI"])==CFBooleanGetTypeID()))return nil;
 if(m[@"updateURL"]&&!sourceURL(m[@"updateURL"]))return nil;
 NSString *binary=[package stringByAppendingPathComponent:m[@"nativeLibrary"]];if(!ordinary(binary,NO)||!nativeDylib(binary)||![binary.stringByResolvingSymlinksInPath hasPrefix:[package.stringByResolvingSymlinksInPath stringByAppendingString:@"/"]])return nil;return m;}
static NSArray *installed(void){NSString *base=folder(@"plugins");if(!base)return @[];NSMutableArray *items=[NSMutableArray array];for(NSString *name in [[NSFileManager.defaultManager contentsOfDirectoryAtPath:base error:NULL] sortedArrayUsingSelector:@selector(compare:)]){if([name hasPrefix:@"."])continue;NSString *path=[base stringByAppendingPathComponent:name];if(!ordinary(path,YES))continue;NSDictionary *m=manifest(path);if(m&&(!scriptID(m[@"id"])||[name isEqual:m[@"id"]])){NSMutableDictionary *item=[m mutableCopy];item[@"directory"]=name;[items addObject:item];}}return items;}
NSDictionary *loader_script_module(NSString *identifier){
 if(!scriptID(identifier))return nil;NSString *base=folder(@"plugins");if(!base)return nil;
 NSString *package=[base stringByAppendingPathComponent:identifier];NSDictionary *m=readJSON([package stringByAppendingPathComponent:@"plugin.json"]);
 if(!m||![m[@"id"] isEqual:identifier])return nil;
 NSData *source=scriptSource(package,m);return source&&[m[@"enabled"] boolValue]?@{@"version":m[@"version"],@"source":source}:nil;
}
static void message(NSString *text);
static NSString *const scriptMarker=@"-- SV2 Extend managed plugin script\n";
static BOOL managedScript(NSString *path){
 struct stat st;if(!ordinary(path,NO)||lstat(path.fileSystemRepresentation,&st)||st.st_size>1024*1024)return NO;
 NSData *data=[NSData dataWithContentsOfFile:path];NSData *marker=[scriptMarker dataUsingEncoding:NSUTF8StringEncoding];
 return data.length>=marker.length&&!memcmp(data.bytes,marker.bytes,marker.length);
}
static NSString *luaLiteral(NSString *value){
 NSMutableString *result=[NSMutableString stringWithString:@"\""];
 NSData *bytes=[value dataUsingEncoding:NSUTF8StringEncoding];const unsigned char *p=bytes.bytes;
 for(NSUInteger i=0;i<bytes.length;i++)[result appendFormat:@"\\%03u",p[i]];
 [result appendString:@"\""];return result;
}
void loader_install_plugin_scripts(const char *raw){
 NSString *data=raw?@(raw):[NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/Dreamtonics/Synthesizer V Studio 2"];
 NSString *scripts=[data stringByAppendingPathComponent:@"scripts"],*base=folder(@"plugins");
 if(!base||!ordinary(scripts,YES)||![scripts isEqual:scripts.stringByResolvingSymlinksInPath])return;
 if(loader_acquire_profile_exclusive("opensv2.loader.plugin-manager","install-scripts")!=LOADER_OK)return;
 @try {
  NSMutableSet *wanted=[NSMutableSet set];NSUInteger index=0;
  for(NSDictionary *item in installed()){
   if(item[@"scriptModule"]||(item[@"enabled"]&&![item[@"enabled"] boolValue]))continue;
   NSString *directory=item[@"directory"];if(!identifier(directory))continue;
   NSString *source=[[base stringByAppendingPathComponent:directory] stringByAppendingPathComponent:@"scripts"];
   if(!ordinary(source,YES)||![source isEqual:source.stringByResolvingSymlinksInPath])continue;
   for(NSString *name in [[NSFileManager.defaultManager contentsOfDirectoryAtPath:source error:NULL] sortedArrayUsingSelector:@selector(compare:)]){
    if(![name.pathExtension isEqual:@"lua"])continue;
    NSString *file=[source stringByAppendingPathComponent:name];struct stat st;
    if(!ordinary(file,NO)||lstat(file.fileSystemRepresentation,&st)||st.st_size>1024*1024)continue;
    NSString *entry=[NSString stringWithFormat:@"opensv2-plugin-%lu.lua",(unsigned long)index++];
    [wanted addObject:entry];NSString *target=[scripts stringByAppendingPathComponent:entry];
    struct stat existing;if(lstat(target.fileSystemRepresentation,&existing)==0&&!managedScript(target))continue;
    NSString *relative=[NSString stringWithFormat:@"/plugins/%@/scripts/%@",directory,name];
    NSString *wrapper=[NSString stringWithFormat:@"%@dofile(assert(os.getenv('OPEN_SV2_LOADER_DATA_DIR'))..%@)\n",scriptMarker,luaLiteral(relative)];
    NSData *content=[wrapper dataUsingEncoding:NSUTF8StringEncoding];
    if(![content writeToFile:target options:NSDataWritingAtomic error:NULL])message(@"插件脚本入口无法保存。");
   }
  }
  for(NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:scripts error:NULL]){
   if([name hasPrefix:@"opensv2-plugin-"]&&[name.pathExtension isEqual:@"lua"]&&![wanted containsObject:name]){
    NSString *path=[scripts stringByAppendingPathComponent:name];if(managedScript(path))[NSFileManager.defaultManager removeItemAtPath:path error:NULL];
   }
  }
 } @finally {loader_release_profile_exclusive("opensv2.loader.plugin-manager","install-scripts");}
}
static NSArray *removals(void){NSString *base=folder(@"plugin-removals");if(!base)return @[];NSMutableArray *items=[NSMutableArray array];for(NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:base error:NULL]){if(![name.pathExtension isEqual:@"json"])continue;NSDictionary *item=readJSON([base stringByAppendingPathComponent:name]);if(identifier(item[@"id"])&&[name isEqual:[item[@"id"] stringByAppendingString:@".json"]]&&identifier(item[@"directory"])&&identifier(item[@"backup"])&&[item[@"name"] isKindOfClass:NSString.class]&&version(item[@"version"])&&[item[@"manifestSHA256"] isKindOfClass:NSString.class]&&[item[@"manifestSHA256"] length]==64&&!builtIn(item[@"id"]))[items addObject:item];}return items;}
static NSArray *pending(void){NSString *base=folder(@"plugin-pending");if(!base)return @[];NSMutableArray *items=[NSMutableArray array];for(NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:base error:NULL]){NSString *p=[base stringByAppendingPathComponent:name];if(identifier(name)&&ordinary(p,YES)){NSDictionary *m=manifest([p stringByAppendingPathComponent:@"package"]);if(m)[items addObject:@{@"id":m[@"id"],@"name":m[@"name"],@"version":m[@"version"],@"operation":@"install"}];}}for(NSDictionary *m in removals())[items addObject:@{@"id":m[@"id"],@"name":m[@"name"],@"version":m[@"version"],@"operation":@"remove"}];return items;}
NSString *loader_plugin_manager_error_message(NSString *code){NSDictionary *messages=@{@"PLUGIN_HTTP_DENIED":@"Extend 已禁止该类扩展请求，请检查联网控制。",@"PLUGIN_DOWNLOAD_FAILED":@"下载未完成，请检查网络后重试。",@"PLUGIN_HTTP_FAILED":@"插件源暂时不可用。",@"PLUGIN_DIRECT_URL_REQUIRED":@"插件源需要提供直接下载链接。",@"PLUGIN_HASH_MISMATCH":@"插件包校验失败，未安装。",@"PLUGIN_METADATA_INVALID":@"插件发布信息格式不正确。",@"PLUGIN_SOURCE_INVALID":@"请输入有效的 HTTPS 发布信息链接。",@"PACKAGE_IDENTITY_MISMATCH":@"下载包与发布的插件或版本不一致。",@"BUILTIN_REQUIRES_LOADER_UPDATE":@"内置插件请随 Loader 一起更新。",@"PLUGIN_VERSION_NOT_NEWER":@"已有相同或更新的插件版本。",@"PLUGIN_UPDATE_ALREADY_PENDING":@"已有待安装版本，请先重新启动。",@"PLUGIN_GUARD_ACTIVE":@"当前插件有启动保护，已保留原包。",@"PLUGIN_MANAGER_BUSY":@"正在处理插件，请稍后重试。",@"PLUGIN_LIMIT_REACHED":@"已达到当前插件数量上限。",@"PACKAGE_PATH_REJECTED":@"插件包包含不允许的文件路径或链接。",@"PACKAGE_MANIFEST_INVALID":@"插件包格式或当前平台不兼容。",@"PLUGIN_STORAGE_UNAVAILABLE":@"插件数据目录不可写。"};return messages[code]?:@"操作未完成，请检查插件包和数据目录。";}
static void message(NSString *text){BOOL code=[text hasPrefix:@"PLUGIN_"]||[text hasPrefix:@"PACKAGE_"]||[text hasPrefix:@"BUILTIN_"];managerError=code?text:nil;managerMessage=code?loader_plugin_manager_error_message(text):text;managerGeneration++;}
NSDictionary *loader_plugin_manager_snapshot(void){if(!NSThread.isMainThread)return @{};NSMutableArray *packages=[NSMutableArray array],*updates=[NSMutableArray array];for(NSDictionary *m in installed())[packages addObject:@{@"id":m[@"id"],@"name":m[@"name"],@"version":m[@"version"],@"enabled":m[@"enabled"]?:@YES,@"updatable":@(sourceURL(m[@"updateURL"]))}];for(NSDictionary *m in availableUpdates.allValues)[updates addObject:@{@"id":m[@"id"],@"name":m[@"name"],@"version":m[@"version"]}];return @{@"generation":@(managerGeneration),@"status":managerMessage?:@"内置插件随 Loader 更新；独立插件可在此安装和检查更新。",@"busy":@(managerBusy),@"lastError":managerError?:@"",@"installed":packages,@"pending":pending(),@"updates":updates};}
// ZIP is parsed in-process. Never launch an unzip helper or accept links/devices.
static NSString *extract(NSData *data,NSString *stage,BOOL *ignored){struct archive *a=archive_read_new();archive_read_support_format_zip(a);if(archive_read_open_memory(a,data.bytes,data.length)!=ARCHIVE_OK){archive_read_free(a);return @"PACKAGE_ARCHIVE_INVALID";}struct archive_entry *entry;unsigned files=0;uint64_t total=0;NSString *error=nil;int result;
 while((result=archive_read_next_header(a,&entry))==ARCHIVE_OK){const char *raw=archive_entry_pathname(entry);NSString *name=raw?[NSString stringWithUTF8String:raw]:nil;if(++files>256||!relative(name)||archive_entry_symlink(entry)||archive_entry_hardlink(entry)){error=@"PACKAGE_PATH_REJECTED";break;}if([name.pathComponents.firstObject isEqual:@"__MACOSX"]||[name.lastPathComponent isEqual:@".DS_Store"]||[name.lastPathComponent hasPrefix:@"._"]){*ignored=YES;archive_read_data_skip(a);continue;}
 NSString *path=[stage stringByAppendingPathComponent:name];mode_t type=archive_entry_filetype(entry);if(type==AE_IFDIR){if(![NSFileManager.defaultManager createDirectoryAtPath:path withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions:@0700} error:NULL]){error=@"PACKAGE_WRITE_FAILED";break;}continue;}if(type!=AE_IFREG||archive_entry_size(entry)<0||archive_entry_size(entry)>64*1024*1024){error=@"PACKAGE_ENTRY_REJECTED";break;}
 if(![NSFileManager.defaultManager createDirectoryAtPath:path.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions:@0700} error:NULL]){error=@"PACKAGE_WRITE_FAILED";break;}int fd=open(path.fileSystemRepresentation,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW,0600);if(fd<0){error=@"PACKAGE_WRITE_FAILED";break;}char buffer[65536];uint64_t entryTotal=0;la_ssize_t n;while((n=archive_read_data(a,buffer,sizeof buffer))>0){total+=(uint64_t)n;entryTotal+=(uint64_t)n;if(total>128*1024*1024||entryTotal>64*1024*1024){error=@"PACKAGE_TOO_LARGE";break;}size_t offset=0;while(offset<(size_t)n){ssize_t written=write(fd,buffer+offset,(size_t)n-offset);if(written<=0){error=@"PACKAGE_WRITE_FAILED";break;}offset+=(size_t)written;}if(error)break;}if(n<0)error=@"PACKAGE_ARCHIVE_INVALID";if(fsync(fd)&&!error)error=@"PACKAGE_WRITE_FAILED";close(fd);if(error)break;
 }
 if(result!=ARCHIVE_EOF&&!error)error=@"PACKAGE_ARCHIVE_INVALID";archive_read_free(a);return error;}
static BOOL preservesStartupGuard(NSDictionary *old, NSDictionary *next) {
 if (next[@"bootstrap"]) return YES;
 return !old[@"bootstrap"] && loader_startup_owner_guard_count([next[@"id"] UTF8String]) == 0;
}
static NSDictionary *queueArchive(NSData *data,NSString *expectedID,NSString *expectedVersion,NSString *updateURL){if(!data||data.length>64*1024*1024)return failure(@"PACKAGE_TOO_LARGE");NSString *staging=folder(@"plugin-staging"),*pendingBase=folder(@"plugin-pending");if(!staging||!pendingBase)return failure(@"PLUGIN_STORAGE_UNAVAILABLE");NSString *stage=[staging stringByAppendingPathComponent:NSUUID.UUID.UUIDString];if(mkdir(stage.fileSystemRepresentation,0700))return failure(@"PLUGIN_STORAGE_UNAVAILABLE");BOOL ignored=NO;NSString *error=extract(data,stage,&ignored),*package=stage;
 if(!error&&![NSFileManager.defaultManager fileExistsAtPath:[package stringByAppendingPathComponent:@"plugin.json"]]){NSArray *names=[NSFileManager.defaultManager contentsOfDirectoryAtPath:stage error:NULL];if(names.count==1)package=[stage stringByAppendingPathComponent:names.firstObject];}
 NSDictionary *m=error?nil:manifest(package);if(!error&&!m)error=@"PACKAGE_MANIFEST_INVALID";if(!error&&m[@"scriptModule"]&&(ignored||![m[@"enabled"] boolValue]))error=@"PACKAGE_MANIFEST_INVALID";if(!error&&builtIn(m[@"id"]))error=@"BUILTIN_REQUIRES_LOADER_UPDATE";if(!error&&((expectedID&&![m[@"id"] isEqual:expectedID])||(expectedVersion&&![m[@"version"] isEqual:expectedVersion])))error=@"PACKAGE_IDENTITY_MISMATCH";
 NSDictionary *old=nil;for(NSDictionary *item in installed())if([item[@"id"] isEqual:m[@"id"]]){if(old){error=@"PLUGIN_ID_AMBIGUOUS";break;}old=item;}if(!error&&old&&compare(m[@"version"],old[@"version"])!=NSOrderedDescending)error=@"PLUGIN_VERSION_NOT_NEWER";
 if(!error&&!preservesStartupGuard(old,m))error=@"PLUGIN_GUARD_ACTIVE";
 NSString *destination=m?[pendingBase stringByAppendingPathComponent:m[@"id"]]:nil;if(!error&&[NSFileManager.defaultManager fileExistsAtPath:destination])error=@"PLUGIN_UPDATE_ALREADY_PENDING";
 if(!error)for(NSDictionary *item in removals())if([item[@"id"] isEqual:m[@"id"]]){error=@"PLUGIN_UPDATE_ALREADY_PENDING";break;}
 if(!error&&!old&&installed().count+pending().count>=29)error=@"PLUGIN_LIMIT_REACHED";
 if(!error){NSString *ready=[staging stringByAppendingPathComponent:[NSUUID.UUID.UUIDString stringByAppendingString:@".ready"]];if(mkdir(ready.fileSystemRepresentation,0700))error=@"PLUGIN_STORAGE_UNAVAILABLE";else{
  NSMutableDictionary *next=[m mutableCopy];if(old[@"enabled"])next[@"enabled"]=old[@"enabled"];if(updateURL)next[@"updateURL"]=updateURL;else if(old[@"updateURL"]&&!next[@"updateURL"])next[@"updateURL"]=old[@"updateURL"];
  if(!saveJSON(next,[package stringByAppendingPathComponent:@"plugin.json"]))error=@"PACKAGE_WRITE_FAILED";
  NSString *hash=old?digest([NSJSONSerialization dataWithJSONObject:old options:NSJSONWritingSortedKeys error:NULL]):@"";
  NSDictionary *intent=@{@"id":m[@"id"],@"version":m[@"version"],@"previous":hash};
  if(!error&&!saveJSON(intent,[ready stringByAppendingPathComponent:@"install.json"]))error=@"PACKAGE_WRITE_FAILED";
  if(!error&&![NSFileManager.defaultManager moveItemAtPath:package toPath:[ready stringByAppendingPathComponent:@"package"] error:NULL])error=@"PACKAGE_WRITE_FAILED";
  if(!error&&![NSFileManager.defaultManager moveItemAtPath:ready toPath:destination error:NULL])error=@"PACKAGE_WRITE_FAILED";
  if(error)[NSFileManager.defaultManager removeItemAtPath:ready error:NULL];
 }}
 [NSFileManager.defaultManager removeItemAtPath:stage error:NULL];if(error)return failure(error);message([NSString stringWithFormat:@"%@ %@ 已准备安装，重新启动后启用。",m[@"name"],m[@"version"]]);return success(@{@"id":m[@"id"],@"version":m[@"version"],@"requiresRestart":@YES});}
@interface ManagerHTTPReply:NSObject
@property(copy) void(^done)(NSData*,NSString*);
@end
@implementation ManagerHTTPReply @end
static void received(int32_t status,int32_t error,const uint8_t *bytes,size_t length,void *context){ManagerHTTPReply *ticket=CFBridgingRelease(context);NSData *data=bytes?[NSData dataWithBytes:bytes length:length]:[NSData data];dispatch_async(dispatch_get_main_queue(),^{ticket.done(data,error?@"PLUGIN_DOWNLOAD_FAILED":status==200?nil:(status>=300&&status<400)?@"PLUGIN_DIRECT_URL_REQUIRED":@"PLUGIN_HTTP_FAILED");});}
static void fetch(NSString *url,void(^done)(NSData*,NSString*)){if(!sourceURL(url)){done(nil,@"PLUGIN_SOURCE_INVALID");return;}ManagerHTTPReply *ticket=[ManagerHTTPReply new];ticket.done=done;void *context=(__bridge_retained void*)ticket;int result=resident_http_request(url.UTF8String,"GET",nil,nil,nil,received,context);if(result!=0){(void)CFBridgingRelease(context);done(nil,result==LOADER_ERR_POLICY_INVALID?@"PLUGIN_HTTP_DENIED":@"PLUGIN_DOWNLOAD_FAILED");}}
static NSDictionary *releaseMetadata(NSData *data){if(data.length>65536)return nil;id m=[NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];return [m isKindOfClass:NSDictionary.class]&&identifier(m[@"id"])&&version(m[@"version"])&&sourceURL(m[@"downloadURL"])&&[m[@"sha256"] isKindOfClass:NSString.class]&&[m[@"sha256"] rangeOfString:@"^[a-fA-F0-9]{64}$" options:NSRegularExpressionSearch].location!=NSNotFound?m:nil;}
static void downloadRelease(NSDictionary *m,NSString *source){message(@"正在下载插件包…");fetch(m[@"downloadURL"],^(NSData *data,NSString *error){if(!error&&![digest(data) isEqual:[m[@"sha256"] lowercaseString]])error=@"PLUGIN_HASH_MISMATCH";NSDictionary *reply=error?failure(error):queueArchive(data,m[@"id"],m[@"version"],source);managerBusy=NO;if(![reply[@"ok"] boolValue])message(reply[@"error"][@"code"]);else managerGeneration++;});}
static void checkNext(NSArray *items,NSUInteger index,NSUInteger failed){if(index>=items.count){managerBusy=NO;message([NSString stringWithFormat:@"检查完成：%lu 个可更新，%lu 个检查失败。内置插件随 Loader 更新。",(unsigned long)availableUpdates.count,(unsigned long)failed]);return;}NSDictionary *item=items[index];fetch(item[@"updateURL"],^(NSData *data,NSString *error){NSDictionary *m=error?nil:releaseMetadata(data);BOOL invalid=!m||![m[@"id"] isEqual:item[@"id"]];if(!invalid&&compare(m[@"version"],item[@"version"])==NSOrderedDescending){NSMutableDictionary *update=[m mutableCopy];update[@"sourceURL"]=item[@"updateURL"];update[@"name"]=item[@"name"];availableUpdates[item[@"id"]]=update;}checkNext(items,index+1,failed+(invalid?1:0));});}
NSDictionary *loader_plugin_manager_call(NSString *method,NSDictionary *args){if(!NSThread.isMainThread)return failure(@"MAIN_THREAD_REQUIRED");if(![args isKindOfClass:NSDictionary.class])return failure(@"INVALID_ARGUMENT");if([method isEqual:@"manager.snapshot"])return success(loader_plugin_manager_snapshot());if(managerBusy)return failure(@"PLUGIN_MANAGER_BUSY");
 if([method isEqual:@"manager.cancel_remove"]){if(args.count!=2||!identifier(args[@"id"])||![args[@"generation"] isEqual:@(managerGeneration)])return failure(@"INVALID_ARGUMENT");for(NSDictionary *item in removals())if([item[@"id"] isEqual:args[@"id"]]){NSString *target=[folder(@"plugins") stringByAppendingPathComponent:item[@"directory"]];if(!ordinary(target,YES))return failure(@"PLUGIN_UPDATE_ALREADY_PENDING");NSString *path=[folder(@"plugin-removals") stringByAppendingPathComponent:[item[@"id"] stringByAppendingString:@".json"]];if(![NSFileManager.defaultManager removeItemAtPath:path error:NULL])return failure(@"PACKAGE_WRITE_FAILED");message(@"已取消删除插件。");return success(loader_plugin_manager_snapshot());}return failure(@"PLUGIN_ID_AMBIGUOUS");}
 if([method isEqual:@"manager.remove"]){
  if(args.count!=2||!identifier(args[@"id"])||![args[@"generation"] isEqual:@(managerGeneration)])return failure(@"INVALID_ARGUMENT");if(builtIn(args[@"id"]))return failure(@"BUILTIN_REQUIRES_LOADER_UPDATE");
  for(NSDictionary *item in pending())if([item[@"id"] isEqual:args[@"id"]])return failure(@"PLUGIN_UPDATE_ALREADY_PENDING");
  NSDictionary *found=nil;for(NSDictionary *item in installed())if([item[@"id"] isEqual:args[@"id"]]){if(found)return failure(@"PLUGIN_ID_AMBIGUOUS");found=item;}if(!found)return failure(@"PLUGIN_ID_AMBIGUOUS");
  NSString *base=folder(@"plugin-removals"),*package=[folder(@"plugins") stringByAppendingPathComponent:found[@"directory"]];if(!base||!package)return failure(@"PLUGIN_STORAGE_UNAVAILABLE");NSData *data=[NSData dataWithContentsOfFile:[package stringByAppendingPathComponent:@"plugin.json"]];if(!data)return failure(@"PACKAGE_MANIFEST_INVALID");
  NSDictionary *intent=@{@"id":found[@"id"],@"name":found[@"name"],@"version":found[@"version"],@"directory":found[@"directory"],@"backup":[@"removed-" stringByAppendingString:NSUUID.UUID.UUIDString],@"manifestSHA256":digest(data)};
  if(!saveJSON(intent,[base stringByAppendingPathComponent:[found[@"id"] stringByAppendingString:@".json"]]))return failure(@"PACKAGE_WRITE_FAILED");message(@"插件已排入删除队列；重新启动后移至备份。");return success(loader_plugin_manager_snapshot());
 }
 if([method isEqual:@"manager.set_enabled"]){
  if(args.count!=3||!identifier(args[@"id"])||!args[@"enabled"]||CFGetTypeID((__bridge CFTypeRef)args[@"enabled"])!=CFBooleanGetTypeID()||![args[@"generation"] isEqual:@(managerGeneration)]||builtIn(args[@"id"]))return failure(@"INVALID_ARGUMENT");
  int lease=loader_acquire_profile_exclusive("opensv2.loader.plugin-manager","set-enabled");if(lease!=LOADER_OK)return failure(@"PLUGIN_PROFILE_BUSY");
  NSDictionary *reply=nil;
  @try{NSDictionary *found=nil;BOOL duplicate=NO;for(NSDictionary *item in installed())if([item[@"id"] isEqual:args[@"id"]]){if(found)duplicate=YES;found=item;}
   if(!found||duplicate)reply=failure(@"PLUGIN_ID_AMBIGUOUS");else{NSString *path=[[folder(@"plugins") stringByAppendingPathComponent:found[@"directory"]] stringByAppendingPathComponent:@"plugin.json"];NSMutableDictionary *value=[readJSON(path) mutableCopy];if(value)value[@"enabled"]=args[@"enabled"];if(!value||!saveJSON(value,path))reply=failure(@"PLUGIN_PACKAGE_WRITE_FAILED");else{message(@"插件启动设置已保存，重新启动后生效。");reply=success(loader_plugin_manager_snapshot());}}
  }@finally{loader_release_profile_exclusive("opensv2.loader.plugin-manager","set-enabled");}return reply;
 }
 if([method isEqual:@"manager.install_local"]){NSString *path=args[@"path"];struct stat st;if(![path isKindOfClass:NSString.class]||!path.isAbsolutePath||!ordinary(path,NO)||lstat(path.fileSystemRepresentation,&st)||st.st_size>64*1024*1024)return failure(@"PLUGIN_PACKAGE_INVALID");return queueArchive([NSData dataWithContentsOfFile:path],nil,nil,nil);}
 if([method isEqual:@"manager.install_url"]){NSString *url=args[@"url"];if(!sourceURL(url))return failure(@"PLUGIN_SOURCE_INVALID");managerBusy=YES;message(@"正在读取插件信息…");fetch(url,^(NSData *data,NSString *error){NSDictionary *m=error?nil:releaseMetadata(data);if(!m){managerBusy=NO;message(error?:@"PLUGIN_METADATA_INVALID");return;}downloadRelease(m,url);});return success(@{@"pending":@YES});}
 if([method isEqual:@"manager.check_updates"]){availableUpdates=[NSMutableDictionary dictionary];NSMutableArray *items=[NSMutableArray array];for(NSDictionary *item in installed())if(sourceURL(item[@"updateURL"]))[items addObject:item];if(!items.count){managerBusy=NO;message(@"没有配置独立插件更新源；内置插件随 Loader 更新。");return success(@{@"pending":@NO});}managerBusy=YES;message(@"正在检查插件更新…");checkNext(items,0,0);return success(@{@"pending":@(managerBusy)});}
 if([method isEqual:@"manager.install_update"]){NSDictionary *m=identifier(args[@"id"])?availableUpdates[args[@"id"]]:nil;if(!m)return failure(@"PLUGIN_UPDATE_NOT_FOUND");managerBusy=YES;downloadRelease(m,m[@"sourceURL"]);return success(@{@"pending":@YES});}
 return failure(@"UNSUPPORTED_MANAGER_METHOD");}
// Recovery uses only private validated relative names. It never replaces an
// unexpected target; failed updates preserve both the pending package and backup.
static void recover(void){NSString *journalBase=folder(@"plugin-transactions"),*base=folder(@"plugins"),*backups=folder(@"plugin-backups");if(!journalBase||!base||!backups)return;for(NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:journalBase error:NULL]){if(![name.pathExtension isEqual:@"json"])continue;NSString *path=[journalBase stringByAppendingPathComponent:name];NSDictionary *j=readJSON(path);if(!identifier(j[@"id"])||!identifier(j[@"target"])||!identifier(j[@"backup"])||![j[@"manifestSHA256"] isKindOfClass:NSString.class])continue;NSString *target=[base stringByAppendingPathComponent:j[@"target"]],*backup=[backups stringByAppendingPathComponent:j[@"backup"]];BOOL targetExists=[NSFileManager.defaultManager fileExistsAtPath:target];
 if(!targetExists&&ordinary(backup,YES)){if([NSFileManager.defaultManager moveItemAtPath:backup toPath:target error:NULL])[NSFileManager.defaultManager removeItemAtPath:path error:NULL];else message(@"插件恢复未完成，已保留备份。");}
 else if(targetExists&&ordinary(target,YES)){NSData *d=[NSData dataWithContentsOfFile:[target stringByAppendingPathComponent:@"plugin.json"]];if(d&&[digest(d) isEqual:j[@"manifestSHA256"]]){NSString *queued=[[folder(@"plugin-pending") stringByAppendingPathComponent:j[@"id"]] stringByAppendingPathComponent:@"package"];if(![NSFileManager.defaultManager fileExistsAtPath:queued])[NSFileManager.defaultManager removeItemAtPath:queued.stringByDeletingLastPathComponent error:NULL];[NSFileManager.defaultManager removeItemAtPath:path error:NULL];}else if(![NSFileManager.defaultManager fileExistsAtPath:backup])[NSFileManager.defaultManager removeItemAtPath:path error:NULL];else message(@"插件恢复存在冲突，已保留原包和备份。");}
 else if(!targetExists&&![NSFileManager.defaultManager fileExistsAtPath:backup])[NSFileManager.defaultManager removeItemAtPath:path error:NULL];
 }}
static void applyRemovals(void){NSString *base=folder(@"plugins"),*backups=folder(@"plugin-backups"),*queue=folder(@"plugin-removals");if(!base||!backups||!queue)return;
 for(NSDictionary *item in removals()){
  NSString *target=[base stringByAppendingPathComponent:item[@"directory"]],*backup=[backups stringByAppendingPathComponent:item[@"backup"]],*intent=[queue stringByAppendingPathComponent:[item[@"id"] stringByAppendingString:@".json"]];BOOL targetExists=[NSFileManager.defaultManager fileExistsAtPath:target],backupExists=[NSFileManager.defaultManager fileExistsAtPath:backup];
  NSString *candidate=targetExists?target:backup;NSDictionary *definition=manifest(candidate);NSData *data=[NSData dataWithContentsOfFile:[candidate stringByAppendingPathComponent:@"plugin.json"]];
  if(!definition||![definition[@"id"] isEqual:item[@"id"]]||![digest(data) isEqual:item[@"manifestSHA256"]]||(targetExists&&backupExists)){message(@"待删除插件已变化，保留文件等待处理。");continue;}
  if(targetExists&&![NSFileManager.defaultManager moveItemAtPath:target toPath:backup error:NULL]){message(@"插件无法移至备份，未删除。");continue;}
#ifdef LOADER_PLUGIN_MANAGER_TESTING
  if(getenv("LOADER_MANAGER_TEST_CRASH_AFTER_REMOVAL"))_exit(86);
#endif
  [NSFileManager.defaultManager removeItemAtPath:intent error:NULL];message([NSString stringWithFormat:@"%@ 已删除，原包保留在备份中。",item[@"name"]]);
 }
}
void loader_apply_pending_plugin_updates(void){static BOOL called;if(!NSThread.isMainThread||called)return;called=YES;
 NSString *queued=folder(@"plugin-pending"),*transactions=folder(@"plugin-transactions"),*removeQueue=folder(@"plugin-removals");if(!queued||!transactions||!removeQueue){message(@"PLUGIN_STORAGE_UNAVAILABLE");return;}if(![NSFileManager.defaultManager contentsOfDirectoryAtPath:queued error:NULL].count&&![NSFileManager.defaultManager contentsOfDirectoryAtPath:transactions error:NULL].count&&!removals().count)return;
 if(loader_acquire_profile_exclusive("opensv2.loader.plugin-manager","startup-apply")!=LOADER_OK){message(@"另一个宿主正在使用此目录，插件安装已保留到下次启动。");return;}
 @try{recover();applyRemovals();NSString *pendingBase=folder(@"plugin-pending"),*base=folder(@"plugins"),*backups=folder(@"plugin-backups"),*journals=folder(@"plugin-transactions");if(!pendingBase||!base||!backups||!journals)return;
 for(NSString *name in [[NSFileManager.defaultManager contentsOfDirectoryAtPath:pendingBase error:NULL] sortedArrayUsingSelector:@selector(compare:)]){if(!identifier(name))continue;NSString *container=[pendingBase stringByAppendingPathComponent:name];if(!ordinary(container,YES))continue;NSString *package=[container stringByAppendingPathComponent:@"package"];NSDictionary *m=manifest(package),*intent=readJSON([container stringByAppendingPathComponent:@"install.json"]);if(!m||!intent||![m[@"id"] isEqual:name]||![intent[@"id"] isEqual:name]||![intent[@"version"] isEqual:m[@"version"]]||builtIn(name))continue;
 NSDictionary *old=nil;BOOL duplicate=NO;for(NSDictionary *item in installed())if([item[@"id"] isEqual:name]){if(old)duplicate=YES;old=item;}NSString *hash=old?digest([NSJSONSerialization dataWithJSONObject:old options:NSJSONWritingSortedKeys error:NULL]):@"";if(duplicate||![hash isEqual:intent[@"previous"]]||(old&&compare(m[@"version"],old[@"version"])!=NSOrderedDescending)){message(@"待安装插件已变化，请重新选择插件包。");continue;}
 if(!preservesStartupGuard(old,m)){message(@"PLUGIN_GUARD_ACTIVE");continue;}
 NSString *targetName=old?old[@"directory"]:name;if(!identifier(targetName)){message(@"旧插件目录无法安全更新。");continue;}NSString *target=[base stringByAppendingPathComponent:targetName];if(!old&&[NSFileManager.defaultManager fileExistsAtPath:target]){message(@"插件目录已存在，未覆盖。");continue;}
 NSString *backupName=[NSString stringWithFormat:@"backup-%@",NSUUID.UUID.UUIDString],*backup=[backups stringByAppendingPathComponent:backupName],*journal=[journals stringByAppendingPathComponent:[NSUUID.UUID.UUIDString stringByAppendingString:@".json"]];NSData *newManifest=[NSData dataWithContentsOfFile:[package stringByAppendingPathComponent:@"plugin.json"]];NSDictionary *transaction=@{@"id":name,@"target":targetName,@"backup":backupName,@"manifestSHA256":digest(newManifest)};if(!saveJSON(transaction,journal)){message(@"无法保存安装事务。");continue;}
 if(old&&![NSFileManager.defaultManager moveItemAtPath:target toPath:backup error:NULL]){[NSFileManager.defaultManager removeItemAtPath:journal error:NULL];message(@"无法备份旧插件，未更新。");continue;}
#ifdef LOADER_PLUGIN_MANAGER_TESTING
 if(getenv("LOADER_MANAGER_TEST_CRASH_AFTER_BACKUP"))_exit(86);
#endif
 if(![NSFileManager.defaultManager moveItemAtPath:package toPath:target error:NULL]){if(old)[NSFileManager.defaultManager moveItemAtPath:backup toPath:target error:NULL];message(@"插件安装失败，原包已保留。");continue;}
 [NSFileManager.defaultManager removeItemAtPath:journal error:NULL];[NSFileManager.defaultManager removeItemAtPath:container error:NULL];message([NSString stringWithFormat:@"%@ %@ 已安装。",m[@"name"],m[@"version"]]);
 }
 }@finally{loader_release_profile_exclusive("opensv2.loader.plugin-manager","startup-apply");}
}
