# SV2 Extend 0.13.1

SV2 Extend provides an in-process plugin Loader, realtime MCP, and Lua/JavaScript extensions for Synthesizer V Studio 2.

- Managed host copy and configurable data profiles.
- Dynamic plugin panels and per-plugin settings.
- Realtime note pitch and pitchDelta curve editing.
- Voicebank reading and selection, native WAV export and cancellation.
- Local/online HTTP requests for Lua and JavaScript.
- Versioned C plugin API and scoped plugin storage.

## Changes in this release

- Open the extracted Loader directly on macOS and Windows. Windows remembers the selected official host. Network control is optional until a plugin requests startup protection.
- Choose **Extend → 安装或更新插件…** and select a single `.sve` file. The Loader chooses the local platform and applies queued installs at restart. Upgrades retain the previous package in the profile backup directory.
- The SDK packages native libraries and Lua entry scripts into one file. The Loader registers menu entries for enabled packages on startup.

## Platform status

Install Synthesizer V Studio 2 Pro first. The supported host used in compatibility checks is SV2 2.3.0. Network transport coverage is documented in `docs/NETWORK-STATUS.md`.

## Downloads

- **Extend-Loader-0.13.1-macOS.zip**. Extract `Extend Loader.app`, move it into `~/Applications`, then open it. Wait for the `Synthesizer V Studio 2 Pro` window and look for Extend in its right toolbar. Hold Option while opening the Loader to select an official installation in a different location. The universal app is ad-hoc signed and has not been notarized.
- **Extend-Loader-0.13.1-Windows-x64.zip**. Extract the complete folder and open `ExtendLauncher.exe`. Approve the network helper if you need host network control.
- **Extend-MCP-0.3.1.sve** for Windows. Select the downloaded `.sve` directly in Extend. Restart through the Loader. macOS includes MCP.

See the [installation and launch instructions](https://github.com/lsy-404/sv2-extend#下载与启动) for first-launch troubleshooting.

License: GPL-3.0-only. Bundled JSON components retain their MIT notices.
