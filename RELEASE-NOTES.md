# Extend 0.13.3

Install Synthesizer V Studio 2 Pro before opening the Loader. The same Loader runs public and separately distributed plugins.

## macOS sign-in

Hold Option when opening the Loader and choose **单次登录** to sign in to one profile. Confirm the macOS prompt and wait for **SV 登录** in the menu bar before signing in. End the session from that menu or quit the selected SV2 instance and approve the switch back to the original app. Use **恢复原版** if you force-quit the Loader. Normal launches bring the same running profile and version to the front and leave the default app unchanged.

## Fixes

- When the editor reconnects after a long dialog or a script rescan, the previous Lua instance stops polling quietly. A rejected reply to a request it already handled still reports the error.
- MCP 0.3.2 for Windows assigns its connection file to the current user. The stdio client keeps its ownership and access checks. The MCP panel and initialization response now show the package version.

## Downloads

| File | Use |
| --- | --- |
| `Extend-Loader-0.13.3-macOS.zip` | Extract and open `Extend Loader.app`. Hold Option on launch to select an installation in a different location. |
| `Extend-Loader-0.13.3-Windows-x64.zip` | Extract the entire folder and open `ExtendLauncher.exe`. Host network control requires administrator approval. |
| `Extend-Lua-1.2.0.sve` | Lua Extend, for the host Lua API |
| `Extend-JS-1.2.0.sve` | JS Extend, for the host JavaScript API |
| `Extend-MCP-0.3.2.sve` | MCP for Windows x64. The macOS Loader includes MCP. |

## Script modules

The Loader provides the built-in script APIs. Starting with 0.13.2 you can also install or update the two modules separately. Open **Extend → 安装或更新插件…**, select the desired `.sve` files one at a time, then quit the host and reopen it through Extend. Leave the plugin files packed.

Each module uses the existing panel and keeps its permission settings. The panel shows the source and version in use. Module availability depends on the host's scripting support. The JavaScript adapter on macOS requires Apple Silicon.

The universal macOS application uses an ad-hoc signature and has not been notarized. For host compatibility and launch details, see the [installation guide](https://github.com/lsy-404/sv2-extend#下载与启动).

GPL-3.0-only. See the included third-party notices for component licenses.
