// Scoped native application-data namespace. No account/session parsing or reload.
#import <Foundation/Foundation.h>
#include <CommonCrypto/CommonDigest.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <execinfo.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <limits.h>
#include <unistd.h>
#include <string.h>
#include <sys/stat.h>
static BOOL privateEntry(NSString *path,BOOL directory){struct stat st;return lstat(path.fileSystemRepresentation,&st)==0&&st.st_uid==getuid()&&!(st.st_mode&0022)&&(directory?S_ISDIR(st.st_mode):(S_ISREG(st.st_mode)&&st.st_nlink==1));}
static NSString *mappedHome;
static char *productDirectory;
static intptr_t hostSlide;
static atomic_bool enabled;
static _Thread_local bool scanning;
struct Check { uintptr_t address; size_t length; const char *hash; };
#if defined(__arm64__)
static const char architecture[] = "arm64";
static const uint8_t expected[16]={0xac,0xfe,0xfc,0x17,0x25,0xc2,0x34,0xd5,0xb2,0x8a,0xe8,0xbf,0x6f,0xfb,0x32,0xb4};
static const struct Check checks[] = {
        {0x1009c76c8ULL,276,"b575f43df42b84766a54b4cd6af4f22eb95ce2003d59d97f77be23a578bdc72c"},
        {0x1009c77dcULL,364,"977becac6ddc7f120bb8e5fbfd15fbe6ab8c0f347e92566b5b7b9ffc6652bb4c"}};
#elif defined(__x86_64__)
static const char architecture[] = "x86_64";
static const uint8_t expected[16]={0x1d,0x57,0xff,0xd5,0x4e,0xfc,0x35,0x8b,0x98,0x39,0x1e,0xdf,0x46,0xd6,0x3d,0x99};
static const struct Check checks[] = {
        {0x100a13210ULL,304,"f8a7b4e0b342373f28ee465c62d8402e2e77f5b42deae0b734cf8be64774d28c"},
        {0x100a13430ULL,448,"5845542dc567ebf13cfd1003cdc4ac00928cd3295d6960807e74c2542dc15a64"}};
#endif
static NSString *scopedHome(void){
    if(!atomic_load_explicit(&enabled,memory_order_acquire) || scanning)return NSHomeDirectory();
    scanning=true;void *stack[64];int count=backtrace(stack,64);bool match=false;
    for(int i=0;i<count && !match;i++){
        uintptr_t pc=(uintptr_t)stack[i]-(uintptr_t)hostSlide;
        for(size_t j=0;j<sizeof checks/sizeof checks[0];j++){
            if(pc-checks[j].address<checks[j].length){match=true;break;}
        }
    }
    scanning=false;return match?mappedHome:NSHomeDirectory();
}
__attribute__((used)) static struct{const void *replacement,*original;} homeInterpose __attribute__((section("__DATA,__interpose")))={(const void*)scopedHome,(const void*)NSHomeDirectory};
const char *loader_host_data_directory(void){return atomic_load_explicit(&enabled,memory_order_acquire)?productDirectory:NULL;}
static BOOL profile(void){
    const struct mach_header_64 *header=NULL;unsigned index=0;for(unsigned i=0;i<_dyld_image_count();i++){const struct mach_header *h=_dyld_get_image_header(i);if(h && h->filetype==MH_EXECUTE){header=(const void*)h;index=i;break;}}if(!header)return NO;
    BOOL match=NO;const struct load_command *command=(const void*)(header+1);
    for(unsigned i=0;i<header->ncmds;i++){if(command->cmd==LC_UUID)match=!memcmp(((const struct uuid_command*)command)->uuid,expected,16);command=(const void*)((const char*)command+command->cmdsize);}if(!match)return NO;hostSlide=_dyld_get_image_vmaddr_slide(index);
    for(unsigned i=0;i<sizeof checks/sizeof checks[0];i++){unsigned char digest[32];CC_SHA256((void*)(hostSlide+checks[i].address),(CC_LONG)checks[i].length,digest);char hex[65];for(unsigned j=0;j<32;j++)snprintf(hex+j*2,3,"%02x",digest[j]);if(strcmp(hex,checks[i].hash))return NO;}return YES;
}
int loader_host_data_install_from_environment(void){
    const char *flag=getenv("OPEN_SV2_ISOLATE_HOST_DATA");if(!flag || strcmp(flag,"1"))return 0;
    char executable[PATH_MAX];uint32_t size=sizeof executable;if(_NSGetExecutablePath(executable,&size)!=0)return -1;const char *name=strrchr(executable,'/');if(!name || strcmp(name+1,"synthv-studio-original") || !profile())return -1;
    const char *root=getenv("OPEN_SV2_LOADER_DATA_DIR"),*home=getenv("OPEN_SV2_HOST_DATA_HOME");if(!root || !home)return -1;
    @autoreleasepool {
        NSString *rawRoot=[NSString stringWithUTF8String:root],*rawHome=[NSString stringWithUTF8String:home];if(!rawRoot.isAbsolutePath || !rawHome.isAbsolutePath)return -1;
        NSString *canonicalRoot=rawRoot.stringByStandardizingPath.stringByResolvingSymlinksInPath,*canonicalHome=rawHome.stringByStandardizingPath.stringByResolvingSymlinksInPath;
        id bound=NSBundle.mainBundle.infoDictionary[@"OpenSV2LoaderDataDirectory"];
        if(bound && (![bound isEqual:canonicalRoot] || ![NSBundle.mainBundle.infoDictionary[@"OpenSV2HostDataNamespace"] isEqual:@YES]))return -1;
        id selection=NSBundle.mainBundle.infoDictionary[@"OpenSV2HostProfile"];
        NSString *expectedHome=[canonicalRoot stringByAppendingPathComponent:@"host-home"];
        if(selection){
            if(!bound||![selection isKindOfClass:NSString.class])return -1;
            NSUUID *uuid=[[NSUUID alloc] initWithUUIDString:selection];if(!uuid||![uuid.UUIDString isEqual:selection])return -1;
            NSString *profiles=[canonicalRoot stringByAppendingPathComponent:@"host-profiles"],*workspace=[profiles stringByAppendingPathComponent:selection];
            expectedHome=[workspace stringByAppendingPathComponent:@"host-home"];
            if(!privateEntry(profiles,YES)||!privateEntry(workspace,YES)||!privateEntry(expectedHome,YES)||!privateEntry([expectedHome stringByAppendingPathComponent:@".loader-host-data.json"],NO))return -1;
        }
        if((selection&&(![rawRoot isEqual:canonicalRoot]||![rawHome isEqual:canonicalHome]))||![canonicalHome isEqual:expectedHome])return -1;
        BOOL directory=NO;if(![NSFileManager.defaultManager fileExistsAtPath:canonicalHome isDirectory:&directory] || !directory)return -1;
        NSData *data=[NSData dataWithContentsOfFile:[canonicalHome stringByAppendingPathComponent:@".loader-host-data.json"]];id marker=data?[NSJSONSerialization JSONObjectWithData:data options:0 error:NULL]:nil;
        if(![marker isKindOfClass:NSDictionary.class] || ![marker[@"kind"] isEqual:@"OpenSV2.host-data.v1"] || ![marker[@"schema"] isKindOfClass:NSNumber.class] || [marker[@"schema"] integerValue]!=1)return -1;
        NSString *product=[canonicalHome stringByAppendingPathComponent:@"Library/Application Support/Dreamtonics/Synthesizer V Studio 2"];
        if(![product.stringByResolvingSymlinksInPath isEqual:product] || ![NSFileManager.defaultManager fileExistsAtPath:product isDirectory:&directory] || !directory)return -1;
        __block BOOL valid=YES;
        NSDirectoryEnumerator *entries=[NSFileManager.defaultManager enumeratorAtURL:[NSURL fileURLWithPath:canonicalHome] includingPropertiesForKeys:@[NSURLIsSymbolicLinkKey] options:0 errorHandler:^BOOL(NSURL *url,NSError *error){(void)url;(void)error;valid=NO;return NO;}];
        if(!entries)return -1;
        for(NSURL *entry in entries){NSNumber *link=nil;NSError *error=nil;if(![entry getResourceValue:&link forKey:NSURLIsSymbolicLinkKey error:&error] || link.boolValue)return -1;}
        if(!valid)return -1;
        mappedHome=[canonicalHome copy];productDirectory=strdup(product.fileSystemRepresentation);if(!productDirectory)return -1;atomic_store_explicit(&enabled,true,memory_order_release);
    }
    fprintf(stderr,"HOST_DATA_NAMESPACE enabled=1 profile=sv2-2.3.0-%s\n",architecture);return 0;
}
