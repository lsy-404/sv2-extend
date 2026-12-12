# 跨平台插件契约

插件以同一 `sdk/include/loader_api.h` C ABI 接入 Loader。Lua/JS 模块与方法名称保持平台无关；原生宿主对象、侧栏、网络与启动过程由各平台 Loader 适配。

插件不得直接依赖宿主地址、Objective-C 类型或 Win32 句柄。需要平台功能时，先检查 API `struct_size`、能力位以及方法返回值。未实现的后端返回 `LOADER_ERR_NOT_SUPPORTED`，不伪造成功。`host_network_blocked` 返回策略状态，验证状态由 receipt 返回。

一个插件包包含多个原生库，在 `plugin.json` 中选择：

```json
{
  "schema": 1,
  "loaderAPI": 1,
  "id": "example.hello",
  "name": "Hello",
  "version": "1.0.0",
  "nativeLibraries": {
    "macos-arm64": "native/macos-arm64/plugin.dylib",
    "macos-x86_64": "native/macos-x86_64/plugin.dylib",
    "windows-x86_64": "native/windows-x86_64/plugin.dll"
  }
}
```

`windows-arm64` 也是预留平台键，目前没有 ARM64 Windows 构建验证。原生库不能跨操作系统共用；源码、接口和包格式可以共用。旧 `nativeLibrary` 仅用于兼容既有 macOS 包。存在 `nativeLibraries` 时不得回退至其他平台。

`sdk/examples/hello_plugin.c` 是同一份 C 源码，已在 macOS 构建 arm64/x86_64 Mach-O，并交叉构建 Windows x64 PE。编译产物不等于 Windows 运行验证。

内置编辑器工具使用两平台一致的 `sv_` 名称。独立 provider 的 MCP 工具名称必须使用 `svext_` 前缀，且引用该 provider 自己声明的方法。示例工具为 `svext_hello_greet`。使用 `sdk/examples/build_hello.py --platform macos-arm64 --platform macos-x86_64 --platform windows-x86_64 --out /absolute/path/hello.sve` 生成单个多平台包。

## 当前平台状态

| 能力 | macOS | Windows x64 |
|---|---|---|
| 共享 C ABI、平台包选择 | 本机验证 | 独立 fixture 实机验证 |
| 启动器拉起宿主并退出 | SV2 验证 | 官方 2.3.0 隔离副本实机验证 |
| 宿主内 provider 注册/请求 | SV2 验证 | fixture 请求和正式宿主插件初始化验证 |
| 动态原生右侧面板 | 2.3.0 arm64 宿主组件、设置读写和生命周期验证 | 官方 2.3.0 安装入口验证分类、停靠、显隐恢复和持久化；缩放及状态刷新已验证 |
| MCP、Lua、JS 原生宿主接入 | SV2 验证 | 2.3.0 隔离宿主已验证 MCP、官方 Lua 与 JS 调用 |
| 声库、pitch、导出后端 | SV2 验证 | 已验证音符组、pitch、声库选择及原生 WAV 混音 |
| 托管数据目录重定向 | SV2 验证 | 托管主程序 Shell 路径重定向验证 |
| 显式网页上下文回收 | WebKit 本机验证；不等于完整隔离 | 不提供破坏性回收；断网保留本地 WebView 页面 |
| 网络隔离验证 | 尚未验证完整覆盖 | 官方 2.3.0 受管宿主与已配置的内嵌 WebView；不覆盖任意后代 |

Windows 支持 `--host <official-synthv-studio.exe> <profile-directory>`。启动器复制完整官方安装，迁移用户数据至独立 profile，原目录和已有数据目标保持原样；受管宿主以当前用户权限运行，在 main 前加载 Core。直接导入和动态解析的 Roaming/Local Shell 查询都重定向至 profile。同一 profile 的运行锁随宿主保持，重复启动被拒绝。受管进程和子进程归属同一 Job，宿主可查询成员。官方目录的文件列表、大小或修改时间变化后，保留旧副本并更新受管程序。

网络控制的覆盖范围以运行时状态为准；Windows 可切换阻断并恢复在线，验证覆盖官方 2.3.0 受支持导入、受管 Job 和完整防火墙规则。profile 路径重定向不限制对其他用户文件的访问。

Windows MCP 服务驻留在 SV2 内。右侧工具栏接入宿主原生 Extend 分类及独立插件分类，面板内容由跟随宿主停靠区域的原生 SV 组件渲染；插件使用相同的声明式 UI API，不直接使用宿主控件。官方 2.3.0 隔离宿主已验证分类打开和关闭，以及实际屏幕缩放 100%→150%→100% 时的面板与字体尺寸；重复提交相同插件状态时焦点和滚动位置保持。客户端使用 `Native/Sv2Mcp.exe --endpoint Profile/outputs/mcp-endpoint.json` 建立 stdio 连接；该程序只转发 MCP，无常驻管理逻辑。内部官方 Lua 后端自动启动，用户无需运行脚本或使用 Lua 面板。入口有官方 2.3.0 的版本与字节校验，后端未就绪时不公布工具。

Windows 插件设置和右侧入口显隐保存在 profile 的 `preferences/windows-plugin-ui.json`；macOS 使用 `preferences/extend-ui.json`。两平台保持同一 SDK 契约，各自渲染面板内容。

macOS arm64 和 Windows x64 的插件面板均使用 SV 宿主组件。Extend 控制中心提供总入口和各插件入口的显隐设置；原脚本面板底部的“打开 Extend 菜单”按钮可恢复隐藏入口。设置按 `section` 分组，并显示 `detail` 说明。macOS 的文件和链接安装流程继续使用系统对话框。

macOS 宿主组件面板已完成程序化的真实宿主检查，包括 Unicode 设置读写、窄面板重排、状态更新时保留草稿、入口持久化和控件销毁；截图及物理鼠标交互尚未完成验证。

已在真实隔离宿主验证读取工程、创建普通音符组、添加与删除音符、音高及 pitchDelta 编辑、过期 guard 拒绝与测试内容清理。主组添加/删除音符会在调用原版前拒绝。隔离宿主已通过声库身份读取和选择，以及 MCP、官方 Lua 和 JS 的原生 WAV 导出。工程声库清单和其他能力按运行时注册情况公布。

## Windows 开发构建

需要 Python 3、x64 MinGW-w64（GNU C++17、assembler、objcopy、objdump）。

```sh
python3 loader/windows/build.py --out /absolute/path/to/windows-build
```

在 Windows 的 MinGW 环境使用 `--prefix ""`，要求无前缀的 `gcc`、`g++`、`objcopy` 和 `objdump` 均在 PATH。构建会产生 `ExtendLauncher.exe`、`ExtendCore.dll`、测试宿主和同源码 Hello 插件。随后在真实 Windows 执行：

```powershell
./loader/windows/smoke.ps1 -BuildDirectory C:\path\to\windows-build
./test/windows_managed_smoke.ps1 -BuildDirectory C:\path\to\windows-build
```

Windows x64 原生 MinGW 构建及上述 smoke 已执行通过。11 项检查覆盖 Core 在宿主 main 前就绪、API PID、插件调用、拒绝私人能力域与未验证的网络 receipt；脚本另确认宿主和 launcher 退出。它是独立测试宿主验证，不代替 SV2 验收。输出只用于测试，不是运行时文件通信协议。构建报告的 `runtimeVerified: false` 表示构建本身不证明运行，运行结果另由 `windows-runtime-results.json` 记录。

Windows 启动采用 suspended 主线程 + pre-start APC，代码在 `DllMain` 之外初始化；没有外部常驻管理器。APC 按 [Microsoft 的启动前 APC 语义](https://learn.microsoft.com/en-us/windows/win32/api/processthreadsapi/nf-processthreadsapi-queueuserapc) 排队，避免在 [DllMain 的 loader lock](https://learn.microsoft.com/en-us/windows/win32/dlls/dllmain) 中初始化插件。独立 fixture 已确认启动时序；官方 2.3.0 已安装入口验证了同 PID Core 与插件驻留。

JSON 依赖固定为 nlohmann/json 3.11.3，Shell 与编辑器入口使用 MinHook；许可证随构建的 THIRD-PARTY-NOTICES.txt 提供。构建不会下载或分发官方 SV2。

SDK 的 64 位 API 表长为 288 字节。profile 独占租约获取、释放和状态位于偏移 208、216、224；网页上下文回收位于 240，命名空间存储读写位于 248/256，网络策略状态位于 264，宿主导航处理器注册和注销位于 272/280；旧字段位置保持。消费者需检查表长、能力位和函数指针。`LOADER_CAP_HOST_NAVIGATION` 表示原生导航处理器接入：注册及回调在主线程，URL 仅在回调期间借用，返回 0 继续、1 已处理、负数拒绝。macOS 新增的 `NSWorkspace openURL:` 接入尚待真实宿主验证。网络策略已应用、连接已排空及整个宿主已隔离是不同条件。未实现的 API 返回 NOT_SUPPORTED。

Windows 受管 profile 的独占租约按 owner 和操作标识管理；已有导出任务或原生渲染忙碌时拒绝获取，持有独占租约时拒绝新导出。租约协调受管操作，不表示宿主中所有模型任务均已静止。导航处理器最多注册 16 个，owner 不得重复；注销后不再回调。

## 接口检查

以下检查比较两平台内置 MCP 名称、方法与描述，并验证 Windows 注册和调用契约。需要 Python 3、MinGW-w64 和 Lua 运行时：

```powershell
python test/check_mcp_contract.py
New-Item -ItemType Directory -Force test/.outputs
g++ -std=c++17 -pthread test/windows_mcp_protocol.cpp -o test/.outputs/mcp-contract.exe
./test/.outputs/mcp-contract.exe
g++ -std=c++17 test/windows_editor_lua_service.cpp -lbcrypt -luser32 -o test/.outputs/editor-contract.exe
./test/.outputs/editor-contract.exe
lua test/script_voice_project_contract.lua
```

这些是接口和模拟工程检查。实际宿主版本、能力注册、声库授权、原生渲染与输出文件仍需在目标宿主验证。

## 运行与安装

解压完整的 `Extend-Loader-*-Windows-x64.zip`，双击其中的 `ExtendLauncher.exe`。找不到官方程序时，选择 `synthv-studio.exe`。初次启用宿主联网控制需要管理员确认。配置和已安装的插件位于 `%LOCALAPPDATA%\SV2Extend\Profile`。

打开受管宿主右侧的 **Extend → 安装或更新插件…**，选择下载的 `.sve` 文件。保持文件原样，无需解压插件。多个插件可以依次选择，退出宿主并重新打开 Extend 后一同生效。升级使用同一 ID 的更高版本，旧版保留在配置目录的 `plugin-backups` 中。

原生包开发者可使用 `python sdk/package_sve.py --out dist macos/plugin windows/plugin` 合并相同 ID、名称、版本和要求的两个构建目录。每个目录包含自己的 `plugin.json` 与清单中列出的文件。
