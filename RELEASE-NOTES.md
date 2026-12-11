# SV2 Extend 0.11.0

SV2 Extend provides an in-process plugin Loader, realtime MCP, and Lua/JavaScript extensions for Synthesizer V Studio 2.

- Managed host copy and configurable data profiles.
- Dynamic plugin panels and per-plugin settings.
- Realtime note pitch and pitchDelta curve editing.
- Voicebank reading and selection, native WAV export and cancellation.
- Local/online HTTP requests for Lua and JavaScript.
- Versioned C plugin API and scoped plugin storage.

## Changes in this release

- Use the Extend panel to remember an offline startup policy or change local and external extension HTTP permissions. Other plugins retain their own offline guards.
- Keep the managed host’s original app name and icon when launching from Finder or the Start menu. Windows opens without a launcher console.
- Run asynchronous Lua and JavaScript HTTP requests on Windows, with cancellation and separate access checks for loopback and remote services.
- Connect Remote Render on Windows and export phrase mixes to WAV files. The panel shows the output path for import. Automatic audio track placement is available on macOS.
- Choose Host network control during Windows setup to install the profile-bound network helper with administrator approval. The local MCP channel stays available offline.

## Platform status

Install Synthesizer V Studio 2 Pro first. The supported host used in compatibility checks is SV2 2.3.0. Network transport coverage is documented in `docs/NETWORK-STATUS.md`.

## Downloads

- **macOS ZIP**. Extract `Extend Loader.app`, move it into `~/Applications`, then open it. Wait for the `Synthesizer V Studio 2 Pro` window and look for Extend in its right toolbar. Hold Option while opening the Loader to select an official installation in a different location. The universal app is ad-hoc signed and has not been notarized.
- **Windows x64 Setup EXE**. Select the official `synthv-studio.exe` and choose the desired components. Open **Extend Loader** from the Start menu after setup.
- **Independent Windows MCP plugin ZIP**. Extract the archive and select its `plugin.json` in the setup wizard. Select **Extend Loader only** on the component page when importing this independent package.
- **SHA256SUMS.txt**. Checksums for the downloadable packages.

See the [installation and launch instructions](https://github.com/lsy-404/sv2-extend#下载与启动) for first-launch troubleshooting.

License: GPL-3.0-only. Bundled JSON components retain their MIT notices.
