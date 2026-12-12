# SV2 Extend 0.13.0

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
- The SDK packages multiple native platforms into one file.

## Platform status

Install Synthesizer V Studio 2 Pro first. The supported host used in compatibility checks is SV2 2.3.0. Network transport coverage is documented in `docs/NETWORK-STATUS.md`.

## Downloads

- **macOS ZIP**. Extract `Extend Loader.app`, move it into `~/Applications`, then open it. Wait for the `Synthesizer V Studio 2 Pro` window and look for Extend in its right toolbar. Hold Option while opening the Loader to select an official installation in a different location. The universal app is ad-hoc signed and has not been notarized.
- **Windows x64 ZIP**. Extract the complete folder and open `ExtendLauncher.exe`. Approve the network helper if you need host network control.
- **Windows MCP plugin**. Select the downloaded `.sve` directly in Extend. Restart through the Loader. macOS includes MCP.
- **SHA256SUMS.txt**. Checksums for the downloadable packages.

See the [installation and launch instructions](https://github.com/lsy-404/sv2-extend#下载与启动) for first-launch troubleshooting.

License: GPL-3.0-only. Bundled JSON components retain their MIT notices.
