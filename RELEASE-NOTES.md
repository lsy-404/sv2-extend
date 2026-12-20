# Extend 0.13.4

Install Synthesizer V Studio 2 Pro before opening the Loader. The same Loader runs public and separately distributed plugins.

## macOS sign-in

Hold Option when opening the Loader. Click **单次登录…** and confirm **开始单次登录**. Approve the macOS prompt if one appears. Wait for **SV 登录** in the menu bar before starting a new sign-in from the selected SV2 window.

Use **结束单次登录并恢复原版** in that menu or quit the selected SV2 and approve the switch back to the original app. Use **恢复原版…** if you force-quit the Loader. Normal launches leave the default app unchanged.

## macOS workspaces

Plugins can select a separate workspace in an isolated Apple Silicon profile. Quit SV2 and reopen the Loader to switch. Each new workspace starts with empty host data. Hold Option and select **回到主工作区** to return without deleting other workspaces. Intel Macs use the original host data.

## Plugin controls

Use **上移** and **下移** in Extend to reorder the plugin list and sidebar buttons. Each profile remembers its order. On Intel Macs, use the **Extend** menu to install, reorder and configure plugins. Plugins can also show the shared host, local HTTP and external HTTP controls.

## Fixes

- Sign-in has its own button in Settings. The Loader checks which copy macOS will open before requesting a temporary change.
- The Loader sets aside inactive builds of the same managed profile so an older copy cannot take the place of the current app. Their files remain in the profile cache for reuse.

## Downloads

| File | Use |
| --- | --- |
| `Extend-Loader-0.13.4-macOS.zip` | Extract and open `Extend Loader.app`. Hold Option on launch to select an installation in a different location. |
| `Extend-Loader-0.13.4-Windows-x64.zip` | Extract the entire folder and open `ExtendLauncher.exe`. Host network control requires administrator approval. |
| `Extend-Lua-1.2.0.sve` | Lua Extend, for the host Lua API |
| `Extend-JS-1.2.0.sve` | JS Extend, for the host JavaScript API |
| `Extend-MCP-0.3.3.sve` | One package for Windows x64 and macOS. On macOS, the installed module replaces the built-in service while enabled and keeps your tool permissions. |

## Script modules

The Loader provides the built-in script APIs. Starting with 0.13.2 you can also install or update the two modules separately. Open **Extend → 安装或更新插件…**, select the desired `.sve` files one at a time, then quit the host and reopen it through Extend. Leave the plugin files packed.

Each module uses the existing panel and keeps its permission settings. The panel shows the source and version in use. Module availability depends on the host's scripting support. The JavaScript adapter on macOS requires Apple Silicon.

The universal macOS application uses an ad-hoc signature and has not been notarized. For host compatibility and launch details, see the [installation guide](https://github.com/lsy-404/sv2-extend#下载与启动).

GPL-3.0 under Responsible Source. See the included third-party notices for component licenses.
