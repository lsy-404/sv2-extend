# SV2 Extend

Synthesizer V Studio 2 的宿主内扩展框架，提供插件加载、实时 MCP、Lua 和 JavaScript 扩展。

## 下载与启动

先安装官方 Synthesizer V Studio 2 Pro。本项目使用 2.3.0 验证宿主兼容性。基础程序和可单独安装的插件各自列在 [GitHub Releases](https://github.com/lsy-404/sv2-extend/releases) 的 Assets 中。

- **macOS**：解压 `Extend-Loader-*-macOS.zip`，把 `Extend Loader.app` 移到 `~/Applications`，再从 Finder 打开。第一次启动需要准备受管副本。完成后会出现名为 **Synthesizer V Studio 2 Pro** 的窗口，在其右侧工具栏可找到 **Extend**。如果官方 SV2 放在其他位置，按住 Option 双击 Loader，选择官方 `.app` 后保存。
- **Windows x64**　解压完整的 `Extend-Loader-*-Windows-x64.zip`，双击其中的 `ExtendLauncher.exe`。找不到官方程序时，选择 `synthv-studio.exe`。初次启用宿主联网控制需要管理员确认。配置和已安装的插件位于 `%LOCALAPPDATA%\SV2Extend\Profile`。

macOS 双击后没有出现 SV2 窗口时，可以在终端直接启动，查看准备阶段的报错：

```sh
"$HOME/Applications/Extend Loader.app/Contents/MacOS/ExtendLoader"
```

宿主启动后的日志在所选 Loader 数据目录下的 `logs/last-launch.log`。如果 macOS 显示了开发者身份验证提示，请先核对下载来源和 SHA256。发布的 macOS 应用使用临时签名，尚未经过 Apple 公证。若确认来源可信，可在「系统设置 → 隐私与安全性」对该应用选择「仍要打开」。

在受管宿主打开 **Extend → 安装或更新插件…**（Windows 和 Apple Silicon 使用右侧栏，Intel Mac 使用顶部菜单），选择下载的 `.sve` 文件。保持文件原样，无需解压插件。多个插件可以依次选择，退出宿主并重新打开 Extend 后一同生效。升级使用同一 ID 的更高版本，旧版保留在配置目录的 `plugin-backups` 中。`Extend-MCP-0.3.3.sve` 可在 Windows x64 和 macOS 上安装。macOS 从 Loader 0.13.4 起，启用独立 MCP 后只运行独立版，原有工具权限保留。

Loader 提供内置脚本接口。自 0.13.2 起，可以通过同一菜单分别安装 `Extend-Lua-*.sve` 和 `Extend-JS-*.sve`。重启后打开 **Lua Extend** 或 **JS Extend** 面板即可查看当前使用的来源和版本。已有脚本和权限设置继续有效。macOS 的 JS 原生接口需要 Apple Silicon。[插件管理说明](docs/PLUGIN-MANAGER.md)

### macOS 工作区

macOS 的隔离配置可以由插件选择独立工作区。新工作区使用空白宿主数据，需要在官方窗口登录。切换时请保存工程、正常退出当前 SV2，再从 Extend Loader 打开。按住 Option 打开设置，可选“回到主工作区”，已有工作区会保留。Intel Mac 从 Loader 0.13.5 起支持 SV2 2.3.0 的隔离配置。升级保留现有数据模式。原先使用原版数据时，请按住 Option 打开设置，勾选“隔离宿主应用数据”，再在独立工作区登录。

### macOS 单次登录

如果网页提示登录成功，原来的 SV2 窗口仍在等待，请按住 Option 打开 Extend Loader。点“单次登录…”，核对配置后点“开始单次登录”。若 macOS 询问是否允许临时切换，请确认。等菜单栏显示“SV 登录”后，从这个窗口重新发起官方登录。

单次登录临时改变当前 macOS 用户的 SV2 登录打开方式。Loader 会暂存同一配置中闲置的旧版应用缓存，保留其文件供下次使用。若 macOS 仍选中其他副本，Loader 会提示并保留原版。期间请只在所选配置中登录。登录后可在“SV 登录”中提前结束，或退出这个 SV2 实例。macOS 如询问是否切回原版，请确认。期间若自行选择了别的应用，Loader 会保留新选择。

普通启动会将同一配置下已打开的当前版本窗口带到前台，系统默认项保持不变。若强制结束了 Loader，或没有同意恢复，请按住 Option 打开 Loader，选择“恢复原版”。这项操作不会启动 SV2。

## 联网控制

在右侧 **Extend** 面板点插件名下的 **上移** 或 **下移**，右侧工具栏会同步调整。顺序保存在当前配置中。隐藏插件入口会保留它的位置。

在 **联网控制** 中可单独设置宿主联网、本机 HTTP 和外部 HTTP。支持联网控制的插件面板也会显示同一组开关。手动阻止宿主联网会保留到下次启动。解除手动断网时，其他插件的离线保护仍然生效。脚本和扩展包在发起新请求时读取扩展权限。本地 MCP 可以在宿主离线时继续编辑。

从 Finder 或资源管理器直接启动后，受管窗口使用原版宿主名称和图标。启动器完成准备后退出。受管数据目录和官方安装保持分离。

## 功能

- Loader 管理宿主副本及可配置数据目录，运行时驻留宿主进程。
- 插件通过版本化 C API 接入，可注册右侧面板和功能设置。
- Extend 面板提供插件安装、更新与设置。macOS 还支持启停和删除。
- MCP 提供编辑器、声库和 WAV 导出工具；工具仅在对应原生能力可用时公布。
- Lua 和 JavaScript 使用相同的编辑器、声库和导出方法，并提供 HTTP 请求。

## 平台

| 平台 | 状态 |
| --- | --- |
| macOS / SV2 2.3.0 arm64 | 本机功能验证 |
| macOS x86_64 | 使用顶部 Extend 菜单管理插件，支持独立工作区和联网控制。已通过通用二进制构建，未做 Intel 实机交互验证 |
| Windows x64 / SV2 2.3.0 | 隔离宿主已验证原生面板、MCP、官方 Lua/JS、声库选择与 WAV 导出 |

网络控制已接入 socket、NSURLSession、Network.framework 和 WebKit；各路径的覆盖状态见 [网络状态](docs/NETWORK-STATUS.md)。

## 构建

macOS 构建需要 Xcode Command Line Tools 和本机安装的 SV2。

```sh
sh loader/macos/build-launcher-app.sh /absolute/path/to/ExtendLoader.app
```

Windows x64 需要 Python 3 和 MinGW-w64：

```powershell
python loader/windows/build.py --prefix "" --out ./build/windows
```

构建不等于安装或宿主运行验证。声库清单与导出接口见 [声库 API](docs/VOICE-API.txt) 和 [WAV 导出 API](docs/EXPORT-API.txt)。

## 目录

- `loader/`：平台启动器与运行时。
- `sdk/`：插件 C ABI、示例和 ABI 检查。
- `plugins/`：MCP、Lua Extend、JavaScript Extend。
- `docs/`：接口、平台和验证范围。

[版本下载](https://github.com/lsy-404/sv2-extend/releases) · [实现状态](docs/IMPLEMENTATION-STATUS.md) · [插件管理](docs/PLUGIN-MANAGER.md) · [声明式扩展包](docs/PACKAGES.md)

## 许可证

GPL-3.0 under Responsible Source，见 [LICENSE](LICENSE)。SV2 MCP 插件中标有 Apache-2.0 under Responsible Source 的文件适用[独立许可](plugins/sv2-mcp/LICENSE)。第三方 JSON 组件、Lua 和 picohttpparser 采用 MIT，MinHook 采用 BSD，声明见 [NOTICE](NOTICE)。
