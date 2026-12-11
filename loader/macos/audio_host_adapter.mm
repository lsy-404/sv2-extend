#include "managed_application.h"
#include "http_access.h"
// Remote audio placement: downloads and composes WAV files, and attaches a file
// to an instrumental track through the host's own audio-track import routine.
#import <Foundation/Foundation.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <CommonCrypto/CommonDigest.h>
#include <libproc.h>
#include <stdio.h>
#include <unistd.h>
#include <vector>
#include <string>
#include "../render_project.h"
extern "C" {
#include "resident_http.h"
}
extern "C" int loader_register_capability_provider(const char*,loader_editor_dispatch,void*,const char*);
namespace {
NSDictionary *failure(NSString *code){return @{@"ok":@NO,@"error":@{@"code":code}};}
NSDictionary *success(id value){return @{@"ok":@YES,@"result":value?:@{}};}
void reply(NSDictionary *value,loader_json_completion complete,void *context){NSData *data=[NSJSONSerialization dataWithJSONObject:value options:0 error:NULL];complete((const char*)data.bytes,data.length,context);}

BOOL validPath(id value){
 if(![value isKindOfClass:NSString.class])return NO;NSString *path=value;
 return path.isAbsolutePath && path.length<=4096 && [path rangeOfString:@"\0"].location==NSNotFound && [path isEqual:path.stringByStandardizingPath];
}
BOOL validWavPath(id value){return validPath(value) && [[value pathExtension].lowercaseString isEqual:@"wav"];}

struct Wave {uint16_t format=0,channels=0,bits=0;uint32_t rate=0;NSData *data;NSUInteger offset=0,length=0;};
BOOL parseWave(NSData *bytes,Wave &wave){
 const uint8_t *b=(const uint8_t*)bytes.bytes;NSUInteger n=bytes.length;
 if(n<12 || memcmp(b,"RIFF",4) || memcmp(b+8,"WAVE",4))return NO;
 NSUInteger at=12;BOOL fmt=NO;
 while(at+8<=n){
  uint32_t size;memcpy(&size,b+at+4,4);NSUInteger body=at+8;
  if(!memcmp(b+at,"fmt ",4) && size>=16 && body+size<=n){
   memcpy(&wave.format,b+body,2);memcpy(&wave.channels,b+body+2,2);memcpy(&wave.rate,b+body+4,4);memcpy(&wave.bits,b+body+14,2);
   if(wave.format==0xfffe && size>=26)memcpy(&wave.format,b+body+24,2);
   fmt=YES;
  }else if(!memcmp(b+at,"data",4)){wave.data=bytes;wave.offset=body;wave.length=MIN((NSUInteger)size,n-body);break;}
  at=body+size+(size&1);
 }
 BOOL pcm=wave.format==1 && (wave.bits==16 || wave.bits==24 || wave.bits==32);
 BOOL floating=wave.format==3 && wave.bits==32;
 return fmt && wave.data && (pcm||floating) && wave.channels>=1 && wave.channels<=2 && wave.rate>=8000 && wave.rate<=192000;
}
float sampleAt(const Wave &wave,NSUInteger frame,unsigned channel){
 unsigned width=wave.bits/8;const uint8_t *p=(const uint8_t*)wave.data.bytes+wave.offset+(frame*wave.channels+channel)*width;
 if(wave.format==3){float v;memcpy(&v,p,4);return v;}
 if(width==2){int16_t v;memcpy(&v,p,2);return v/32768.f;}
 if(width==3){int32_t v=(int32_t)((uint32_t)p[0]<<8|(uint32_t)p[1]<<16|(uint32_t)p[2]<<24);return (v>>8)/8388608.f;}
 int32_t v;memcpy(&v,p,4);return v/2147483648.f;
}
NSDictionary *describe(const Wave &wave){
 NSUInteger frames=wave.length/(wave.channels*(wave.bits/8));
 return @{@"sampleRate":@(wave.rate),@"channels":@(wave.channels),@"bitDepth":@(wave.bits),@"frames":@(frames),@"duration":@((double)frames/wave.rate)};
}
BOOL publish(NSData *data,NSString *path,BOOL replace){
 NSString *temporary=[path.stringByDeletingLastPathComponent stringByAppendingPathComponent:[NSString stringWithFormat:@".%@.%@.tmp",path.lastPathComponent,NSUUID.UUID.UUIDString]];
 if(![data writeToFile:temporary atomically:NO])return NO;
 // Same-directory rename; RENAME_EXCL refuses an existing destination.
 if(renamex_np(temporary.fileSystemRepresentation,path.fileSystemRepresentation,replace?0:RENAME_EXCL)!=0){[NSFileManager.defaultManager removeItemAtPath:temporary error:NULL];return NO;}
 return YES;
}

NSDictionary *compose(NSDictionary *args){
 NSString *output=args[@"output"],*prune=args[@"prune"],*keep=args[@"keep"];NSArray *clips=args[@"clips"];NSNumber *rate=args[@"sampleRate"];
 if(!validWavPath(output) || ![clips isKindOfClass:NSArray.class] || clips.count>4096 || ![rate isKindOfClass:NSNumber.class] || rate.intValue<8000 || rate.intValue>192000)return failure(@"INVALID_ARGUMENT");
 if(prune && (![prune isKindOfClass:NSString.class] || [prune rangeOfString:@"^[A-Za-z0-9_]{1,64}$" options:NSRegularExpressionSearch].location==NSNotFound || ![output.lastPathComponent hasPrefix:[prune stringByAppendingString:@"-"]]))return failure(@"INVALID_ARGUMENT");
 if(keep && !validWavPath(keep))return failure(@"INVALID_ARGUMENT");
 NSString *directory=output.stringByDeletingLastPathComponent;
 if([NSFileManager.defaultManager fileExistsAtPath:output])return failure(@"OUTPUT_EXISTS");
 std::vector<Wave> waves;std::vector<double> starts;unsigned channels=1;double end=0;
 for(id clip in clips){
  if(![clip isKindOfClass:NSDictionary.class] || !validWavPath(clip[@"path"]) || ![clip[@"at"] isKindOfClass:NSNumber.class])return failure(@"INVALID_ARGUMENT");
  NSData *bytes=[NSData dataWithContentsOfFile:clip[@"path"] options:NSDataReadingMappedIfSafe error:NULL];Wave wave;
  if(!bytes || !parseWave(bytes,wave))return failure(@"INVALID_CLIP");
  if(wave.rate!=(uint32_t)rate.intValue)return failure(@"CLIP_SAMPLE_RATE_MISMATCH");
  channels=MAX(channels,(unsigned)wave.channels);double at=[clip[@"at"] doubleValue];
  end=MAX(end,at+(double)(wave.length/(wave.channels*(wave.bits/8)))/wave.rate);waves.push_back(wave);starts.push_back(at);
 }
 NSUInteger frames=(NSUInteger)ceil(MAX(end,0.0)*rate.intValue);if(frames<1)frames=1;
 if(frames>(NSUInteger)rate.intValue*3600)return failure(@"OUTPUT_TOO_LONG");
 uint32_t dataBytes=(uint32_t)(frames*channels*4);
 NSMutableData *file=[NSMutableData dataWithLength:44+dataBytes];uint8_t *h=(uint8_t*)file.mutableBytes;
 uint32_t riff=36+dataBytes,fmtSize=16,sampleRate=rate.unsignedIntValue,byteRate=sampleRate*channels*4;uint16_t format=3,ch=channels,align=channels*4,bits=32;
 memcpy(h,"RIFF",4);memcpy(h+4,&riff,4);memcpy(h+8,"WAVEfmt ",8);memcpy(h+16,&fmtSize,4);memcpy(h+20,&format,2);memcpy(h+22,&ch,2);memcpy(h+24,&sampleRate,4);memcpy(h+28,&byteRate,4);memcpy(h+32,&align,2);memcpy(h+34,&bits,2);memcpy(h+36,"data",4);memcpy(h+40,&dataBytes,4);
 float *mix=(float*)(h+44);
 for(size_t i=0;i<waves.size();i++){
  const Wave &wave=waves[i];NSUInteger count=wave.length/(wave.channels*(wave.bits/8));long long first=llround(starts[i]*rate.intValue);
  for(NSUInteger f=0;f<count;f++){long long target=first+(long long)f;if(target<0)continue;if((NSUInteger)target>=frames)break;
   for(unsigned c=0;c<channels;c++)mix[target*channels+c]+=sampleAt(wave,f,wave.channels==1?0:c);}
 }
 if(!publish(file,output,NO))return failure(@"OUTPUT_PUBLISH_FAILED");
 // Earlier mixes of the same track, except the one still attached until the caller swaps it.
 if(prune)for(NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:directory error:NULL]){
  NSString *path=[directory stringByAppendingPathComponent:name];
  if([name hasPrefix:[prune stringByAppendingString:@"-"]] && [name.pathExtension.lowercaseString isEqual:@"wav"] && ![path isEqual:output] && ![path isEqual:keep])[NSFileManager.defaultManager removeItemAtPath:path error:NULL];
 }
 return success(@{@"path":output,@"frames":@(frames),@"channels":@(channels),@"sampleRate":rate,@"duration":@((double)frames/rate.intValue)});
}

void fetch(NSDictionary *args,loader_json_completion complete,void *context){
 NSString *url=args[@"url"],*directory=args[@"directory"],*name=args[@"name"];NSDictionary *headers=args[@"headers"];
 NSURLComponents *parts=[url isKindOfClass:NSString.class]?[NSURLComponents componentsWithString:url]:nil;
 if(!parts || ![@[@"http",@"https"] containsObject:parts.scheme.lowercaseString] || !parts.host.length || parts.user || parts.password || url.length>8192 || !validPath(directory) || ![name isKindOfClass:NSString.class] || [name rangeOfString:@"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$" options:NSRegularExpressionSearch].location==NSNotFound || (headers && (![headers isKindOfClass:NSDictionary.class] || headers.count>16))){reply(failure(@"INVALID_ARGUMENT"),complete,context);return;}
 for(id key in headers)if(![key isKindOfClass:NSString.class] || ![headers[key] isKindOfClass:NSString.class] || [headers[key] rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location!=NSNotFound){reply(failure(@"INVALID_ARGUMENT"),complete,context);return;}
 NSString *path=[directory stringByAppendingPathComponent:[name stringByAppendingString:@".wav"]];
 BOOL isDirectory=NO;
 if(![NSFileManager.defaultManager fileExistsAtPath:directory isDirectory:&isDirectory]){
  if(![NSFileManager.defaultManager createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:NULL]){reply(failure(@"DIRECTORY_UNWRITABLE"),complete,context);return;}
 }else if(!isDirectory){reply(failure(@"DIRECTORY_UNWRITABLE"),complete,context);return;}
 NSData *existing=[NSData dataWithContentsOfFile:path];Wave cached;
 if(existing && parseWave(existing,cached)){NSMutableDictionary *result=[describe(cached) mutableCopy];result[@"path"]=path;result[@"cached"]=@YES;reply(success(result),complete,context);return;}
 if(!loader_extension_http_allowed(parts.host)){reply(failure(@"HTTP_ACCESS_DENIED"),complete,context);return;}
 struct Pending {loader_json_completion complete;void *context;};
 NSDictionary *job=@{@"path":path};auto *pending=new Pending{complete,context};
 void *opaque=(__bridge_retained void*)@[job,[NSValue valueWithPointer:pending]];
 int started=resident_http_request(url.UTF8String,"GET",headers,nil,nil,[](int32_t status,int32_t error,const uint8_t *body,size_t length,void *raw){
  NSArray *box=CFBridgingRelease(raw);NSString *target=box[0][@"path"];auto *state=(Pending*)[box[1] pointerValue];
  NSDictionary *value;Wave wave;NSData *data=[NSData dataWithBytes:body length:length];
  if(error)value=@{@"ok":@NO,@"error":@{@"code":@"HTTP_TRANSPORT_ERROR",@"transportCode":@(error)}};
  else if(status!=200)value=@{@"ok":@NO,@"error":@{@"code":@"HTTP_STATUS",@"status":@(status)}};
  else if(!parseWave(data,wave))value=failure(@"INVALID_AUDIO");
  else if(!publish(data,target,NO) && ![NSFileManager.defaultManager fileExistsAtPath:target])value=failure(@"OUTPUT_PUBLISH_FAILED");
  else {NSMutableDictionary *result=[describe(wave) mutableCopy];result[@"path"]=target;result[@"cached"]=@NO;value=success(result);}
  reply(value,state->complete,state->context);delete state;
 },opaque);
 if(started!=LOADER_OK){CFBridgingRelease(opaque);delete pending;reply(failure(@"HTTP_BROKER_UNAVAILABLE"),complete,context);}
}

void upload(NSDictionary *args,loader_json_completion complete,void *context){
 NSString *url=args[@"url"],*path=args[@"path"],*method=args[@"method"]?:@"PUT";NSDictionary *headers=args[@"headers"];BOOL discard=[args[@"deleteAfter"] isEqual:@YES];
 NSURLComponents *parts=[url isKindOfClass:NSString.class]?[NSURLComponents componentsWithString:url]:nil;
 if(!parts || ![@[@"http",@"https"] containsObject:parts.scheme.lowercaseString] || !parts.host.length || parts.user || parts.password || url.length>8192 || !validWavPath(path) || ![@[@"PUT",@"POST"] containsObject:method] || (headers && (![headers isKindOfClass:NSDictionary.class] || headers.count>16))){reply(failure(@"INVALID_ARGUMENT"),complete,context);return;}
 for(id key in headers)if(![key isKindOfClass:NSString.class] || ![headers[key] isKindOfClass:NSString.class] || [headers[key] rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location!=NSNotFound){reply(failure(@"INVALID_ARGUMENT"),complete,context);return;}
 if(!loader_extension_http_allowed(parts.host)){reply(failure(@"HTTP_ACCESS_DENIED"),complete,context);return;}
 NSData *data=[NSData dataWithContentsOfFile:path];Wave wave;
 if(!data || data.length>16*1024*1024 || !parseWave(data,wave)){reply(failure(@"INVALID_AUDIO"),complete,context);return;}
 NSMutableDictionary *fields=[headers?:@{} mutableCopy];fields[@"Content-Type"]=@"audio/wav";
 struct Pending {loader_json_completion complete;void *context;char *path;};auto *pending=new Pending{complete,context,discard?strdup(path.fileSystemRepresentation):nullptr};
 int started=resident_http_request(url.UTF8String,method.UTF8String,fields,data,nil,[](int32_t status,int32_t error,const uint8_t *body,size_t length,void *raw){
  auto *state=(Pending*)raw;NSString *text=[[NSString alloc] initWithBytes:body length:MIN(length,(size_t)65536) encoding:NSUTF8StringEncoding];
  NSDictionary *value=error?@{@"ok":@NO,@"error":@{@"code":@"HTTP_TRANSPORT_ERROR",@"transportCode":@(error)}}:success(@{@"status":@(status),@"body":text?:@""});
  if(state->path && !error && status>=200 && status<300)unlink(state->path);
  free(state->path);reply(value,state->complete,state->context);delete state;
 },pending);
 if(started!=LOADER_OK){free(pending->path);delete pending;reply(failure(@"HTTP_BROKER_UNAVAILABLE"),complete,context);}
}

void invoke(const char *method,const char *arguments,loader_json_completion complete,void *context,void *owner){
 (void)owner;id args=[NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:arguments length:strlen(arguments)] options:0 error:NULL];
 if(![args isKindOfClass:NSDictionary.class]){reply(failure(@"INVALID_ARGUMENT"),complete,context);return;}
 if(!strcmp(method,"audio.fetch")){fetch(args,complete,context);return;}
 if(!strcmp(method,"audio.upload")){upload(args,complete,context);return;}
 if(!strcmp(method,"audio.project")){
  std::string raw(arguments);
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY,0),^{loader_render_project(raw.c_str(),complete,context);});
  return;
 }
 if(!strcmp(method,"audio.compose")){
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY,0),^{@autoreleasepool{NSDictionary *value;@try{value=compose(args);}@catch(NSException *e){(void)e;value=failure(@"COMPOSE_FAILED");}reply(value,complete,context);}});
  return;
 }
 reply(failure(@"UNSUPPORTED_HOST_CAPABILITY"),complete,context);
}

#if defined(__arm64__)
intptr_t slide;BOOL ready;
NSString *captureToken;NSDictionary *operation,*captured;NSTimeInterval captureTime;unsigned captures;
using MakeString=uintptr_t(*)(const char*);using ReleaseString=void(*)(void*);
using ImportTrack=void(*)(void*,const void*);using SetAudio=double(*)(void*,const void*,bool);using BeginTransaction=void(*)(void*);
const uintptr_t kProjectVtable=0x1015a11c0ULL,kTrackVtable=0x1015a1f80ULL,kBeginTransaction=0x1010b3144ULL;

NSDictionary *attach(uintptr_t root){
 uintptr_t project=root?*(uintptr_t*)(root+0x2b50):0;
 if(!project || *(uintptr_t*)project!=(uintptr_t)(slide+kProjectVtable))return failure(@"PROJECT_UNRECOGNIZED");
 uintptr_t vtable=*(uintptr_t*)project;if(*(uintptr_t*)(vtable+0x48)!=(uintptr_t)(slide+kBeginTransaction))return failure(@"PROJECT_UNRECOGNIZED");
 NSDictionary *args=operation[@"arguments"];NSString *path=args[@"path"];NSInteger index=[args[@"trackIndex"] integerValue];
 int32_t count=*(int32_t*)(project+0xcc);uintptr_t *tracks=*(uintptr_t**)(project+0xc0);
 uintptr_t track=0;
 if(index>0){
  if(index>count || !tracks)return failure(@"TRACK_NOT_FOUND");
  track=tracks[index-1];
  if(!track || *(uintptr_t*)track!=(uintptr_t)(slide+kTrackVtable) || *(uint8_t*)(track+0x459)!=1)return failure(@"TRACK_NOT_INSTRUMENTAL");
 }
 uintptr_t file=((MakeString)(slide+0x100662a08ULL))(path.fileSystemRepresentation);if(!file)return failure(@"NATIVE_STRING_UNAVAILABLE");
 double duration=0;BOOL created=index<=0;
 if(created){
  ((BeginTransaction)(slide+kBeginTransaction))((void*)project);
  ((ImportTrack)(slide+0x1009a8e14ULL))((void*)root,&file);
  index=*(int32_t*)(project+0xcc);tracks=*(uintptr_t**)(project+0xc0);
  track=index>count?tracks[index-1]:0;
 }else{
  // No undo record: replacing rendered audio must not interleave with the user's edit history.
  duration=((SetAudio)(slide+0x100e00a7cULL))((void*)(track+0x408),&file,false);
 }
 ((ReleaseString)(slide+0x100699298ULL))(&file);
 if(!track || *(uintptr_t*)track!=(uintptr_t)(slide+kTrackVtable) || *(uint8_t*)(track+0x459)!=1)return failure(@"ATTACH_READBACK_FAILED");
 uintptr_t audio=*(uintptr_t*)(track+0x408+0x1e8);if(audio)duration=*(double*)(audio+0x38);
 return success(@{@"trackIndex":@(index),@"created":@(created),@"duration":@(duration)});
}

BOOL install(){
 if(!loader_managed_application(YES))return NO;
 const struct mach_header_64 *header=nullptr;unsigned image=0;for(unsigned i=0;i<_dyld_image_count();i++){auto h=_dyld_get_image_header(i);if(h && h->filetype==MH_EXECUTE){header=(const struct mach_header_64*)h;image=i;break;}}if(!header)return NO;
 const uint8_t uuid[16]={0xac,0xfe,0xfc,0x17,0x25,0xc2,0x34,0xd5,0xb2,0x8a,0xe8,0xbf,0x6f,0xfb,0x32,0xb4};BOOL matched=NO;auto command=(const struct load_command*)(header+1);for(unsigned i=0;i<header->ncmds;i++){if(command->cmd==LC_UUID)matched=!memcmp(((const struct uuid_command*)command)->uuid,uuid,16);command=(const struct load_command*)((const char*)command+command->cmdsize);}if(!matched)return NO;
 slide=_dyld_get_image_vmaddr_slide(image);
 struct Check{uintptr_t address;size_t length;const char *hash;};Check checks[]={
{0x1009a8e14ULL,364,"dd71fbd5b30d858ecf1f5fd50fa29b18d25c481157b7f6b02248c7b93a153465"},
{0x100e00a7cULL,2212,"a3df9911902c88fa7800dca8a6dd1f9729c53d4c2e0dda5193d26963c91f0eed"},
{0x100d8d050ULL,732,"1b6e2f72512629dd74bab3ee62df8ea5eeb5a72edad28b30e16817d2702308bf"},
{0x100dc0910ULL,1532,"74f1404c0379cf87c87a858d8e834f36b41575a8394b62554bb4acacaf485437"},
{0x100e033d0ULL,564,"98f7c0e557f138d19a93c8c5e4093d7e763a0e87d1eddb39099e85a445552b1d"},
{0x1010b3144ULL,68,"6fde1ff5cb3da9df806a25e506ea403c2c80d3fc8125e303cbd245005ec31f82"},
{0x100662a08ULL,400,"9963a491a5f165175660f70d89ab96313f835d78533c254cb9bf55da99a6f147"},
{0x100699298ULL,44,"f79a7305b5ef0e3115ede6956943945e726c6ea451df8a01f2dc4312ac25af1c"},
 };for(auto c:checks){unsigned char digest[32];CC_SHA256((void*)(slide+c.address),(CC_LONG)c.length,digest);char text[65];for(unsigned i=0;i<32;i++)snprintf(text+2*i,3,"%02x",digest[i]);if(strcmp(text,c.hash))return NO;}
 return YES;
}
#endif
}

extern "C" int loader_export_hook_ready(void);
extern "C" int loader_audio_capability_install(void){
 return loader_register_capability_provider("loader.audio",invoke,NULL,"{\"methods\":[\"audio.fetch\",\"audio.compose\",\"audio.upload\",\"audio.project\"],\"formats\":[\"wav\"],\"limits\":{\"downloadBytes\":8388608,\"requestTimeoutSeconds\":8}}");
}
#if defined(__arm64__)
extern "C" int loader_audio_host_install(void){if(!NSThread.isMainThread)return -1;if(!ready)ready=loader_export_hook_ready() && install();return ready?0:-1;}
extern "C" int loader_audio_capture_pending(void){return captureToken && captures==0 && NSProcessInfo.processInfo.systemUptime-captureTime<=.5;}
extern "C" void loader_audio_capture_perform(void *root){
 captures++;
 try{@try{captured=attach((uintptr_t)root);}@catch(NSException *e){(void)e;captured=failure(@"ATTACH_FAILED");}}catch(...){captured=failure(@"ATTACH_FAILED");}
}
extern "C" NSDictionary *loader_audio_call(NSString *method,NSDictionary *arguments){
 if(!NSThread.isMainThread)return failure(@"MAIN_THREAD_REQUIRED");if(![arguments isKindOfClass:NSDictionary.class])return failure(@"INVALID_ARGUMENT");
 if([method isEqual:@"audio.native_status"])return success(@{@"attachable":@(ready)});
 if(!ready)return failure(@"AUDIO_NATIVE_UNAVAILABLE");
 if([method isEqual:@"audio.capture.begin"]){
  if(captureToken && NSProcessInfo.processInfo.systemUptime-captureTime<=.5)return failure(@"AUDIO_CAPTURE_BUSY");
  NSDictionary *args=arguments[@"arguments"];
  if(arguments.count!=2 || ![arguments[@"operation"] isEqual:@"attach"] || ![args isKindOfClass:NSDictionary.class] || !validPath(args[@"path"]) || ![args[@"trackIndex"] isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)args[@"trackIndex"])==CFBooleanGetTypeID())return failure(@"INVALID_ARGUMENT");
  NSString *extension=[args[@"path"] pathExtension].lowercaseString;
  if(![@[@"wav",@"aif",@"aiff",@"flac"] containsObject:extension] || ![NSFileManager.defaultManager isReadableFileAtPath:args[@"path"]])return failure(@"AUDIO_FILE_UNSUPPORTED");
  operation=[arguments copy];captured=nil;captures=0;captureTime=NSProcessInfo.processInfo.systemUptime;captureToken=NSUUID.UUID.UUIDString;return success(@{@"token":captureToken});
 }
 if([method isEqual:@"audio.capture.end"]){
  if(arguments.count!=1 || ![arguments[@"token"] isEqual:captureToken])return failure(@"AUDIO_CAPTURE_TOKEN_MISMATCH");
  NSDictionary *result=captures==1 && captured?captured:failure(captures?@"AUDIO_CAPTURE_COUNT":@"AUDIO_CAPTURE_MISSING");
  captureToken=nil;operation=nil;captured=nil;return result;
 }
 return failure(@"UNSUPPORTED_HOST_CAPABILITY");
}
#else
extern "C" int loader_audio_host_install(void){return -1;}
extern "C" int loader_audio_capture_pending(void){return 0;}
extern "C" void loader_audio_capture_perform(void *root){(void)root;}
extern "C" NSDictionary *loader_audio_call(NSString *method,NSDictionary *arguments){(void)arguments;return [method isEqual:@"audio.native_status"]?success(@{@"attachable":@NO}):failure(@"AUDIO_NATIVE_UNAVAILABLE");}
#endif
