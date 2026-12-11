#include "http_access.h"
// Remote Render side panel: server settings, the voices a server offers, and
// the status reported by the running Remote Render script.
#import <Foundation/Foundation.h>
#include "resident_http.h"
extern int loader_register_plugin_ui(const char*,loader_plugin_ui_event,void*);
extern int loader_update_plugin_ui(const char*,const char*,void*);
extern int loader_script_menu_invoke(NSString *title);
static const char *kIdentifier="opensv2.remote-render";
static NSString *const kDefaultServer=@"http://127.0.0.1:8790";
static NSString *const kNoVoice=@"未连接";
static NSDictionary *settings;
static NSArray<NSDictionary*> *voices;
static NSDictionary *serverInfo;
static NSString *connection=@"未连接",*syncStatus;
static NSTimeInterval heartbeat;
static uintptr_t fetchGeneration,stopSerial;

static NSDictionary *failure(NSString *code){return @{@"ok":@NO,@"error":@{@"code":code}};}
static NSString *encode(id value){NSData *data=[NSJSONSerialization dataWithJSONObject:value options:0 error:NULL];return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];}
static BOOL running(void){return heartbeat>0 && NSProcessInfo.processInfo.systemUptime-heartbeat<6;}
static NSArray *voiceChoices(void){NSMutableArray *ids=[NSMutableArray array];for(NSDictionary *v in voices)[ids addObject:v[@"id"]];return ids.count?ids:@[kNoVoice];}
static NSArray *fields(void){
 NSArray *choices=voiceChoices();
 return @[@{@"key":@"server",@"title":@"服务端地址",@"type":@"text",@"default":kDefaultServer},
          @{@"key":@"token",@"title":@"访问令牌（可选）",@"type":@"text",@"default":@""},
          @{@"key":@"voice",@"title":@"声库",@"type":@"choice",@"choices":choices,@"default":choices.firstObject}];
}
static NSDictionary *sidebar(void){
 NSMutableArray *rows=[NSMutableArray arrayWithObject:@{@"type":@"label",@"text":[@"服务端：" stringByAppendingString:connection]}];
 for(NSDictionary *v in voices)[rows addObject:@{@"type":@"label",@"text":[NSString stringWithFormat:@"%@ · %@ · %@",v[@"name"],v[@"id"],v[@"language"]]}];
 [rows addObject:@{@"type":@"label",@"text":running()?[@"同步中：" stringByAppendingString:syncStatus?:@"已启动"]:@"同步未运行"}];
 if(!running())[rows addObject:@{@"type":@"button",@"id":@"refresh",@"text":@"刷新声库"}];
 if(running())[rows addObject:@{@"type":@"button",@"id":@"stop",@"text":@"停止同步"}];
 else [rows addObject:@{@"type":@"button",@"id":@"start",@"text":@"开始同步"}];
 return @{@"title":@"Remote Render",@"rows":rows};
}
static void publish(void){loader_update_plugin_ui(kIdentifier,encode(@{@"status":running()?@"同步中":connection,@"sidebar":sidebar(),@"settings":fields()}).UTF8String,(void*)kIdentifier);}
static NSString *server(void){
 NSString *s=[settings[@"server"] isKindOfClass:NSString.class]?settings[@"server"]:kDefaultServer;
 s=[s stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];while([s hasSuffix:@"/"])s=[s substringToIndex:s.length-1];return s;
}
static NSString *token(void){NSString *t=settings[@"token"];return [t isKindOfClass:NSString.class]?[t stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet]:@"";}

static void received(int32_t status,int32_t error,const uint8_t *body,size_t length,void *context){
 NSData *data=[NSData dataWithBytes:body length:length];uintptr_t ticket=(uintptr_t)context;
 dispatch_async(dispatch_get_main_queue(),^{
  if(ticket!=fetchGeneration)return;
  id info=error||status!=200?nil:[NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
  NSMutableArray *list=[NSMutableArray array];
  if([info isKindOfClass:NSDictionary.class] && [info[@"voices"] isKindOfClass:NSArray.class])
   for(id v in info[@"voices"])if([v isKindOfClass:NSDictionary.class] && [v[@"id"] isKindOfClass:NSString.class] && [v[@"id"] length] && [v[@"id"] length]<=256)
    [list addObject:@{@"id":v[@"id"],@"name":[v[@"name"] isKindOfClass:NSString.class]?v[@"name"]:v[@"id"],@"language":[v[@"language"] isKindOfClass:NSString.class]?v[@"language"]:@"any"}];
  if(list.count){voices=list;serverInfo=info;connection=[NSString stringWithFormat:@"已连接，%lu 个声库",(unsigned long)list.count];}
  else {voices=nil;serverInfo=nil;connection=error?@"无法连接":status==401?@"令牌无效":[NSString stringWithFormat:@"无可用声库（HTTP %d）",status];}
  publish();
 });
}
static void refresh(void){
 voices=nil;serverInfo=nil;
 uintptr_t ticket=++fetchGeneration;NSString *url=[server() stringByAppendingString:@"/v1/info"];
 NSURLComponents *parts=[NSURLComponents componentsWithString:url];
 if(!parts || ![@[@"http",@"https"] containsObject:parts.scheme.lowercaseString] || !parts.host.length || parts.user || parts.password){voices=nil;serverInfo=nil;connection=@"地址无效";publish();return;}
 NSString *host=parts.host.lowercaseString;
 if(token().length && ![parts.scheme.lowercaseString isEqual:@"https"] && ![@[@"localhost",@"127.0.0.1",@"::1",@"[::1]"] containsObject:host]){connection=@"外部令牌连接需要 HTTPS";publish();return;}
 if(!loader_extension_http_allowed(parts.host)){voices=nil;serverInfo=nil;connection=@"Extend 已禁止此网络请求";publish();return;}
 connection=@"连接中";publish();
 NSDictionary *headers=token().length?@{@"Authorization":[@"Bearer " stringByAppendingString:token()]}:nil;
 if(resident_http_request(url.UTF8String,"GET",headers,nil,nil,received,(void*)ticket)!=LOADER_OK){connection=@"无法连接";publish();}
}
static void event(const char *json,void *owner){
 (void)owner;id value=[NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:json length:strlen(json)] options:0 error:NULL];
 if(![value isKindOfClass:NSDictionary.class])return;
 if([value[@"kind"] isEqual:@"settings"]){
  NSDictionary *next=value[@"settings"];BOOL endpoint=![next[@"server"] isEqual:settings[@"server"]] || ![next[@"token"] isEqual:settings[@"token"]];
  settings=[next copy];if(endpoint){++stopSerial;refresh();}
 }else if([value[@"kind"] isEqual:@"action"]){
  if([value[@"action"] isEqual:@"refresh"] && !running())refresh();
  else if([value[@"action"] isEqual:@"stop"] && running()){++stopSerial;}
  else if([value[@"action"] isEqual:@"start"] && !running()){
   if(loader_script_menu_invoke(@"Remote Render")!=0){syncStatus=nil;connection=@"找不到 Remote Render 脚本";publish();}
  }
 }
}

int loader_remote_render_panel_install(void){
 if(!NSThread.isMainThread)return -1;
 NSDictionary *descriptor=@{@"id":@(kIdentifier),@"name":@"Remote Render",@"version":@"1.0",@"status":connection,@"sidebar":sidebar(),@"settings":fields()};
 return loader_register_plugin_ui(encode(descriptor).UTF8String,event,(void*)kIdentifier)==LOADER_OK?0:-1;
}

NSDictionary *loader_remote_render_call(NSString *method,NSDictionary *arguments){
 if(!NSThread.isMainThread)return failure(@"MAIN_THREAD_REQUIRED");
 if(![arguments isKindOfClass:NSDictionary.class])return failure(@"INVALID_ARGUMENT");
 if([method isEqual:@"remote.config"]){
  if(arguments.count)return failure(@"INVALID_ARGUMENT");
  NSDictionary *voice=nil;for(NSDictionary *v in voices)if([v[@"id"] isEqual:settings[@"voice"]])voice=v;
  if(!voice)voice=voices.firstObject;
  NSMutableDictionary *result=[@{@"server":server(),@"token":token(),@"voices":voices?:@[]} mutableCopy];
  result[@"stopSerial"]=@(stopSerial);
  result[@"running"]=@(running());
#if !defined(__arm64__)
  result[@"scriptSetup"]=@YES;
#endif
  if(voice)result[@"voice"]=voice;
  if(serverInfo)result[@"info"]=serverInfo;
  return @{@"ok":@YES,@"result":result};
 }
 if([method isEqual:@"remote.status"]){
  NSString *text=arguments[@"text"];id stopped=arguments[@"stopped"];
  if((text && (![text isKindOfClass:NSString.class] || text.length>256)) || (stopped && ![stopped isKindOfClass:NSNumber.class]))return failure(@"INVALID_ARGUMENT");
  BOOL changed=YES;
  if([stopped boolValue]){heartbeat=0;syncStatus=nil;}
  else {
   changed=!running() || (text && ![text isEqual:syncStatus]);
   heartbeat=NSProcessInfo.processInfo.systemUptime;
   if(text)syncStatus=[text copy];
  }
  if(changed)publish();
  // Restores the start button once a stopped script no longer reports.
  NSTimeInterval beat=heartbeat;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW,7*NSEC_PER_SEC),dispatch_get_main_queue(),^{if(heartbeat==beat && !running())publish();});
  return @{@"ok":@YES,@"result":@{@"running":@(running())}};
 }
 return failure(@"UNSUPPORTED_HOST_CAPABILITY");
}
