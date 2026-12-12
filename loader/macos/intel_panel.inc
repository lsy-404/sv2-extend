#import <AppKit/AppKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

@interface ExtendIntelMenu : NSObject <NSMenuDelegate>
@property(nonatomic,strong) NSMenuItem *entry;
@property(nonatomic,strong) NSTimer *timer;
@property(nonatomic,copy) NSString *message;
@property(nonatomic,strong) NSMutableDictionary<NSString *,NSMenu *> *pluginMenus;
- (void)install;
- (void)openPlugin:(NSString *)identifier;
@end

@implementation ExtendIntelMenu
- (NSMenuItem *)item:(NSString *)title menu:(NSMenu *)menu action:(NSString *)action args:(NSDictionary *)args {
 NSMenuItem *item=[[NSMenuItem alloc] initWithTitle:title action:action?@selector(perform:):nil keyEquivalent:@""];
 item.target=self;item.representedObject=action?@{@"action":action,@"args":args?:@{}}:nil;item.enabled=action!=nil;[menu addItem:item];return item;
}
- (NSMenu *)submenu:(NSString *)title in:(NSMenu *)parent {
 NSMenuItem *item=[[NSMenuItem alloc] initWithTitle:title action:nil keyEquivalent:@""];
 NSMenu *menu=[[NSMenu alloc] initWithTitle:title];menu.autoenablesItems=NO;item.submenu=menu;[parent addItem:item];return menu;
}
- (void)install {
 NSMenu *main=NSApp.mainMenu;if(!main)return;
 if(self.entry&&[main.itemArray containsObject:self.entry])return;
 self.entry=[[NSMenuItem alloc] initWithTitle:@"Extend" action:nil keyEquivalent:@""];
 NSMenu *menu=[[NSMenu alloc] initWithTitle:@"Extend"];menu.autoenablesItems=NO;menu.delegate=self;self.entry.submenu=menu;[main addItem:self.entry];
}
- (void)networkItems:(NSMenu *)menu {
 if(!network.available)return;network.refresh();
 [self item:@(network.status) menu:menu action:nil args:nil];
 if(*network.host_action)[self item:@(network.caption()) menu:menu action:@"network" args:@{@"key":@(network.host_action)}];
 NSMenuItem *local=[self item:@"允许扩展请求本机服务" menu:menu action:@"network" args:@{@"key":@"local",@"value":@(!network.allowed(true))}];local.state=network.allowed(true)?NSControlStateValueOn:NSControlStateValueOff;
 NSMenuItem *online=[self item:@"允许扩展请求外部服务" menu:menu action:@"network" args:@{@"key":@"online-http",@"value":@(!network.allowed(false))}];online.state=network.allowed(false)?NSControlStateValueOn:NSControlStateValueOff;
 if(*network.message)[self item:@(network.message) menu:menu action:nil args:nil];
}
- (void)plugin:(NSDictionary *)plugin menu:(NSMenu *)menu index:(NSUInteger)index count:(NSUInteger)count {
 NSString *pid=plugin[@"id"];[self item:plugin[@"status"]?:@"" menu:menu action:nil args:nil];
 for(NSDictionary *row in plugin[@"sidebar"][@"rows"]){if([row[@"type"] isEqual:@"button"])[self item:row[@"text"] menu:menu action:@"ui.action" args:@{@"id":pid,@"action":row[@"id"]}];else [self item:row[@"text"] menu:menu action:nil args:nil];}
 for(NSDictionary *field in plugin[@"settings"]){NSString *key=field[@"key"],*type=field[@"type"],*title=field[@"title"];id value=plugin[@"values"][key];
  if([type isEqual:@"boolean"]){NSMenuItem *item=[self item:title menu:menu action:@"ui.set_setting" args:@{@"id":pid,@"key":key,@"value":@(![value boolValue])}];item.state=[value boolValue]?NSControlStateValueOn:NSControlStateValueOff;}
  else if([type isEqual:@"choice"]){NSMenu *choices=[self submenu:title in:menu];for(NSString *choice in field[@"choices"]){NSMenuItem *item=[self item:choice menu:choices action:@"ui.set_setting" args:@{@"id":pid,@"key":key,@"value":choice}];item.state=[choice isEqual:value]?NSControlStateValueOn:NSControlStateValueOff;}}
  else [self item:[title stringByAppendingString:@"…"] menu:menu action:@"edit" args:@{@"id":pid,@"key":key,@"type":type,@"title":title}];
 }
 if([plugin[@"sidebar"][@"networkControls"] boolValue]){[menu addItem:NSMenuItem.separatorItem];[self networkItems:menu];}
 [menu addItem:NSMenuItem.separatorItem];if(index>0)[self item:@"上移" menu:menu action:@"ui.move" args:@{@"id":pid,@"direction":@"up"}];if(index+1<count)[self item:@"下移" menu:menu action:@"ui.move" args:@{@"id":pid,@"direction":@"down"}];
}
- (void)menuNeedsUpdate:(NSMenu *)menu {
 [menu removeAllItems];self.pluginMenus=[NSMutableDictionary dictionary];NSDictionary *snapshot=loader_plugin_ui_call(@"ui.snapshot",@{})[@"result"];if(!snapshot){[self item:@"插件状态不可用" menu:menu action:nil args:nil];return;}
 if(self.message.length)[self item:self.message menu:menu action:nil args:nil];
 if(![snapshot[@"canPersist"] boolValue])[self item:@"设置无法保存" menu:menu action:nil args:nil];
 [self item:@"安装或更新插件…" menu:menu action:@"install" args:nil];[self item:@"从链接安装…" menu:menu action:@"url" args:nil];[self item:@"检查插件更新" menu:menu action:@"manager.check_updates" args:nil];
 NSDictionary *manager=snapshot[@"manager"];if([manager[@"status"] length])[self item:manager[@"status"] menu:menu action:nil args:nil];
 for(NSDictionary *update in manager[@"updates"])[self item:[NSString stringWithFormat:@"更新 %@ 至 %@",update[@"name"],update[@"version"]] menu:menu action:@"manager.install_update" args:@{@"id":update[@"id"]}];
 for(NSDictionary *pending in manager[@"pending"]){[self item:[NSString stringWithFormat:@"%@ · %@ %@",[pending[@"operation"] isEqual:@"remove"]?@"待删除":@"待重启",pending[@"name"],pending[@"version"]] menu:menu action:nil args:nil];if([pending[@"operation"] isEqual:@"remove"])[self item:[NSString stringWithFormat:@"取消删除 %@",pending[@"name"]] menu:menu action:@"manager.cancel_remove" args:@{@"id":pending[@"id"]}];}
 [menu addItem:NSMenuItem.separatorItem];NSMenu *net=[self submenu:@"联网控制" in:menu];[self networkItems:net];
 NSArray *plugins=snapshot[@"plugins"];NSUInteger index=0;for(NSDictionary *plugin in plugins){NSMenu *sub=[self submenu:plugin[@"name"] in:menu];self.pluginMenus[plugin[@"id"]]=sub;[self plugin:plugin menu:sub index:index++ count:plugins.count];}
 if([manager[@"installed"] count]){NSMenu *packages=[self submenu:@"已安装插件" in:menu];for(NSDictionary *package in manager[@"installed"]){NSString *pid=package[@"id"];NSMenu *sub=[self submenu:package[@"name"] in:packages];[self item:[NSString stringWithFormat:@"版本 %@",package[@"version"]] menu:sub action:nil args:nil];NSMenuItem *enabled=[self item:@"随宿主启动（重启生效）" menu:sub action:@"manager.set_enabled" args:@{@"id":pid,@"enabled":@(![package[@"enabled"] boolValue])}];enabled.state=[package[@"enabled"] boolValue]?NSControlStateValueOn:NSControlStateValueOff;[self item:@"移除插件（重启生效）" menu:sub action:@"manager.remove" args:@{@"id":pid}];}}
}
- (void)reply:(NSDictionary *)reply manager:(BOOL)isManager {
 self.message=[reply[@"ok"] boolValue]?nil:(isManager?loader_plugin_manager_error_message(reply[@"error"][@"code"]):[NSString stringWithFormat:@"操作未保存：%@",reply[@"error"][@"code"]?:@"UNKNOWN"]);
}
- (void)perform:(NSMenuItem *)item {
 NSString *action=item.representedObject[@"action"];NSMutableDictionary *args=[item.representedObject[@"args"] mutableCopy];
 if([action isEqual:@"network"]){NSString *key=args[@"key"];if([key isEqual:@"local"]||[key isEqual:@"online-http"]){network.change_access([key isEqual:@"local"]?network_settings::Local:network_settings::Online,[args[@"value"] boolValue]);syncAccess();}else network.change_host(key.UTF8String);self.message=@(network.message);return;}
 if([action isEqual:@"install"]){NSOpenPanel *panel=[NSOpenPanel openPanel];panel.allowedContentTypes=@[[UTType typeWithFilenameExtension:@"sve"]];[panel beginWithCompletionHandler:^(NSModalResponse result){if(result==NSModalResponseOK)[self reply:loader_plugin_manager_call(@"manager.install_local",@{@"path":panel.URL.path}) manager:YES];}];return;}
 if([action isEqual:@"url"]||[action isEqual:@"edit"]){
  NSAlert *alert=[NSAlert new];alert.messageText=[action isEqual:@"url"]?@"从链接安装插件":args[@"title"];
  NSString *key=args[@"key"];
  BOOL secret=[@[@"token",@"apikey",@"password",@"secret"] containsObject:key.lowercaseString?:@""];
  NSTextField *field=[[(secret?NSSecureTextField.class:NSTextField.class) alloc] initWithFrame:NSMakeRect(0,0,360,24)];
  if(key)for(NSDictionary *plugin in loader_plugin_ui_call(@"ui.snapshot",@{})[@"result"][@"plugins"])
   if([plugin[@"id"] isEqual:args[@"id"]])field.stringValue=[plugin[@"values"][key] description]?:@"";
  alert.accessoryView=field;alert.window.initialFirstResponder=field;[alert addButtonWithTitle:@"确定"];[alert addButtonWithTitle:@"取消"];if([alert runModal]!=NSAlertFirstButtonReturn)return;
  if([action isEqual:@"url"]){[self reply:loader_plugin_manager_call(@"manager.install_url",@{@"url":field.stringValue}) manager:YES];return;}
  id value=field.stringValue;if([args[@"type"] isEqual:@"integer"]){NSScanner *scanner=[NSScanner scannerWithString:field.stringValue];long long number;if(![scanner scanLongLong:&number]||!scanner.isAtEnd){self.message=@"请输入有效整数";return;}value=@(number);}args=[@{@"id":args[@"id"],@"key":args[@"key"],@"value":value} mutableCopy];action=@"ui.set_setting";
 }
 NSDictionary *snapshot=loader_plugin_ui_call(@"ui.snapshot",@{})[@"result"];BOOL manager=[action hasPrefix:@"manager."];if([@[@"manager.set_enabled",@"manager.remove",@"manager.cancel_remove"] containsObject:action])args[@"generation"]=snapshot[@"manager"][@"generation"];else if(!manager)args[@"generation"]=snapshot[@"generation"];
 [self reply:manager?loader_plugin_manager_call(action,args):loader_plugin_ui_call(action,args) manager:manager];
}
- (void)openPlugin:(NSString *)identifier {[self install];NSMenu *menu=self.entry.submenu;if(!menu)return;[self menuNeedsUpdate:menu];if(identifier)menu=self.pluginMenus[identifier];if(menu)[menu popUpMenuPositioningItem:nil atLocation:NSEvent.mouseLocation inView:nil];}
@end

static ExtendIntelMenu *intelMenu;
extern "C" int loader_intel_menu_prepare(void){dispatch_async(dispatch_get_main_queue(),^{if(!intelMenu){intelMenu=[ExtendIntelMenu new];intelMenu.timer=[NSTimer scheduledTimerWithTimeInterval:1 repeats:YES block:^(NSTimer *timer){(void)timer;[intelMenu install];}];}[intelMenu install];});return 0;}
extern "C" int loader_intel_menu_open(const char *identifier){if(!NSThread.isMainThread)return -1;[intelMenu openPlugin:identifier?@(identifier):nil];return intelMenu?0:-1;}
