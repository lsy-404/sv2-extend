# 插件安装与更新

打开 **Extend → 安装或更新插件…**（Windows 和 Apple Silicon 使用右侧栏，Intel Mac 使用顶部菜单），选择下载的 `.sve` 文件。保持文件原样，无需解压插件。多个插件可以依次选择，退出宿主并重新打开 Extend 后一同生效。升级使用同一 ID 的更高版本，旧版保留在配置目录的 `plugin-backups` 中。

Lua 与 JS 各有独立的函数开关，包括工程声库清单。MCP 工具可逐项关闭，关闭后从 tools/list 移除且 tools/call 拒绝执行。macOS 关闭 MCP 会停止监听，重新开启会更换 token；Windows 关闭时拒绝请求，但命名管道监听保持活动。官方编辑器 provider 使用的内部 Lua 原生适配不受用户脚本总开关影响。

## 调整插件顺序

在 **Extend** 中找到插件，点 **上移** 或 **下移**。Intel Mac 使用同名插件子菜单。管理列表和右侧按钮随即更新，保留当前打开的面板、插件设置和显隐状态。顺序按配置保存，首次出现的新插件排在自定义列表末尾。

## 独立插件包

一个 `.sve` 文件对应一个原生插件或脚本模块。原生插件可以包含多个平台的原生库。包采用 ZIP 的存储模式（ZIP_STORED），根目录包含 `plugin.json`。清单中的 `nativeLibraries` 和 `nativeHelpers` 按平台选取。需要在 Windows 首次启用前阻止宿主联网的插件可以在 `startupGuard` 中声明 `windows-x86_64` 对应的保护名称。原生插件以当前用户权限在宿主内运行，请只安装可信来源的文件。

macOS 的“从链接安装”接受 HTTPS 发布信息 JSON。

发布信息格式：

```json
{
  "id": "example.hello",
  "version": "1.0.1",
  "downloadURL": "https://example.com/Extend-Hello-1.0.1.sve",
  "sha256": "64位小写十六进制SHA256"
}
```

首次通过链接安装会记录发布信息地址；也可在包的 `plugin.json` 中提供 `updateURL`。更新检查只读取配置的独立插件来源。没有来源时会明确提示，不会声称全部为最新版。Windows x64 和 macOS 使用同一个 `Extend-MCP-0.3.3.sve`。macOS 需要 Loader 0.13.4 或更新版本。启用独立包并重启后，现有 MCP 面板使用独立模块，停用或移除独立模块并重启后使用内置版。MCP 总开关控制服务是否可用。

两个平台均在宿主内读取本地包，最多 256 项、总包不超过 64 MiB。拒绝目录越界、链接、重复路径和不匹配的本机架构。macOS 的解包总量上限为 128 MiB。版本支持一至三段非负整数。

macOS 删除独立插件先排入队列，重启前可以取消；重启后将原包移至备份，不永久擦除。删除与待安装更新相互排斥，文件外部变化时保留原样。

安装先排入队列，重启时才应用，不会卸载正在使用的 DLL/dylib。已有包保留备份，并用事务记录恢复中断。应用更新需要 Loader 的独占 profile lease；其他宿主仍使用同一 profile 时保持队列。独立包可设置“随宿主启动（重启生效）”；这与插件自身提供的即时功能开关不同，已加载的原生代码保留至宿主退出。

持久启动联网 guard 用于崩溃恢复时在下一次宿主 main 前请求阻断。损坏或不安全的策略文件按阻断处理；它不等于完整联网隔离验证。

Windows 从受管宿主的 Extend 面板安装本地包。更新时核对已确认的归档和旧版清单。启动保护无法应用时不会启用依赖它的版本。macOS 的链接更新和移除仅在对应菜单中提供。

## Lua Extend 和 JS Extend

Loader 0.13.2 起可分别安装 `Extend-Lua-1.2.0.sve` 和 `Extend-JS-1.2.0.sve`。面板下方显示当前使用的“Loader 内置”或“独立插件”和版本。两个模块沿用原有脚本调用方式、联网控制和函数开关。安装后退出所有使用该配置的宿主，再从 Loader 打开。

在 macOS 的 Extend 面板中，关闭“使用独立模块”或选择“移除独立模块”，重启后使用 Loader 内置版。“启用插件”控制当前脚本接口是否可用。

| 模块 | 插件 ID | `scriptModule` 文件 |
| --- | --- | --- |
| Lua Extend | `opensv2.lua-extend` | `lua/sv2_extend.lua` |
| JS Extend | `opensv2.javascript-extend` | `sv2_extend.js` |

模块包使用仓库中各自的 `plugin.json` 和单个脚本文件，可以附带 `LICENSE.txt`。脚本须为非空 UTF-8 文本，最大 1 MiB。JavaScript 模块须使用 ASCII。Loader 提供 Lua 的 JSON 库和内置编辑器服务。两个模块 ID 禁止声明原生库或其他入口。

在仓库根目录构建两份插件包。

```sh
python3 sdk/package_sve.py --out dist plugins/lua-extend
python3 sdk/package_sve.py --out dist plugins/javascript-extend
```

## 原生插件的脚本入口

使用 `python3 sdk/package_sve.py --out dist --resources resources macos windows` 合并平台目录，各目录须提供同一插件的清单及其声明的文件。默认输出 `Extend-<插件名>-<版本>.sve`。可用 `--name` 指定简短文件名。

`--resources` 目录下的 `scripts/*.lua` 提供宿主菜单入口，`lua/*.lua` 提供插件模块。脚本可从 `OPEN_SV2_LOADER_DATA_DIR` 获取当前配置目录，模块位于该目录的 `plugins/<id>/lua`。Windows 会在内部 Lua 运行时启动后执行 `runtime/startup.lua`。单个脚本上限为 1 MiB。

原生插件可导出 `loader_plugin_script_v1`。启用并初始化成功后，脚本用 `Extend.request("plugin.<id>/<method>", arguments)` 调用该插件。回调接收方法名和 JSON 对象字符串，返回 UTF-8 JSON，结构为 `{"ok":true,"result":{}}` 或 `{"ok":false,"error":{"code":"..."}}`。
