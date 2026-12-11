# Remote Render

Remote Render 把 SV2 人声轨交给远程声库渲染，结果以音频轨放回工程。渲染以乐句为单位增量进行：修改一个音符只重渲它所在的乐句，删除的乐句从音频中移除。

## 组成

- `PROTOCOL.md`：客户端与渲染服务端之间的 HTTP 协议。
- `remote_render.lua`、`remote_render_core.lua`：官方 Lua 脚本端。Extend Loader 安装后出现在“脚本 → SV2 Extend → Remote Render”。
- Loader 内的 Remote Render 面板（macOS arm64 和 Windows x64）：服务端设置、可用声库与同步状态。
- `server/reference_server.py`：只依赖 Python 标准库的参考服务端，内置 `ref.sine` 正弦声音，用于联调。
- `voicerender.lua`：VoiceRender 脚本。装有 SV2 和声库的机器由唤醒代理按需启动 SV2，脚本向服务端上报本机声库，逐个领取乐句，用 SV2 渲染并导出 WAV 后上传。脚本菜单中名为 VoiceRender，只在唤醒代理设置的环境中运行。

## 使用

```sh
python3 plugins/remote-render/server/reference_server.py --port 8790
```

1. 在 **Extend** 里允许渲染服务所需的 HTTP 访问。本机参考服务用本机 HTTP，远程服务用外部 HTTP。宿主可以保持离线。使用外部令牌时请配置 HTTPS。
2. 在 Windows x64 或 Apple Silicon 上，从右侧 **Remote Render** 面板连接服务，选择声库，点 **开始同步**。也可从脚本菜单运行 Remote Render。Intel Mac 从脚本菜单启动，依次填写服务端地址、可选令牌和声库 ID。
3. 在 Apple Silicon 上，支持原生导入的宿主会在当前工程建立或更新每条人声轨对应的 `(Remote)` 音频轨。重新渲染时保留旧乐句，最长等待 15 秒。
4. Windows 和 Intel Mac 先保存 SVP。首次混音完整后，工程旁会生成 `<工程名> (Remote).svp`。副本把原人声轨静音，新增音频轨沿用对应的混音器设置。源文件保持原样，重名时自动编号。请打开副本试听。每次另存前先保存最新编辑，未保存的音符或速度变化会阻止导出。
5. Windows 后续修改可点 **另存带混音的工程副本**。Intel Mac 在乐句变化并完成渲染后另存。使用 **停止同步** 或宿主的中止脚本命令结束同步。更改地址或令牌后需重新连接并启动。

面板令牌存储在当前配置的设置文件中。Intel Mac 脚本输入的令牌仅用于本次会话。

音频保存在工程旁的 `<工程名>.remote-render/`。移动工程时请一并保留目录。支持原位导入的宿主可在未保存时使用 Loader 数据目录下的 `plugin-data/remote-render/`。

## Lua Extend 音频接口

| 方法 | 说明 |
| --- | --- |
| `Extend.audio.fetch({url, headers, directory, name}, cb)` | 下载 WAV 到 `directory/name.wav`，已存在时直接返回；8 MiB、8 秒上限。 |
| `Extend.audio.compose({output, sampleRate, clips, prune, keep}, cb)` | 把 `clips`（`{path, at}`，`at` 为秒）混成一个 32 位浮点 WAV；所有片段采样率须与 `sampleRate` 一致。给出 `prune` 时，输出文件名须以 `<prune>-` 开头，完成后删除同目录其他 `<prune>-*.wav`，`keep` 指定的文件除外。 |
| `Extend.audio.project({project, tracks, tempo}, cb)` | 读取已保存的 SVP，按主音组 ID、音符及速度核对混音，另存副本并返回 `path`。仅接受工程缓存目录中的浮点 WAV。 |
| `Extend.audio.attach({path, trackIndex})` | 同步调用。`trackIndex` 为 0 时用宿主自己的导入流程新建音频轨（一条撤销记录）；否则替换该音频轨的文件（不写撤销记录）。返回 `{trackIndex, created, duration}`。 |
| `Extend.audio.upload({url, path, method, headers, deleteAfter}, cb)` | 以 `PUT`（默认）或 `POST` 上传一个 WAV（16 MiB 以内）；`deleteAfter` 为 true 时上传成功后删除本地文件。返回 `{status, body}`。 |
| `Extend.audio.attachable()` | 当前宿主是否支持 `attach`。 |

工程副本与混音使用 Lua Extend 的“合成混音文件”开关。脚本通过 `Extend.request('remote.config')` 读取面板设置和所选声库，通过 `remote.status` 上报同步状态。

## VoiceRender

托管服务端在 Cloudflare 上接收客户端请求，把乐句排队交给 VoiceRender。VoiceRender 机器上的唤醒代理与服务端保持一条 WebSocket；有乐句排队而 VoiceRender 未在领取时，服务端发出唤醒，代理以 `LOADER_PROBE_BLOCK_HOST_AT_START=1`（宿主断网，插件请求遵守独立的 HTTP 权限）和下列环境启动 Extend Loader：

| 变量 | 含义 |
| --- | --- |
| `OPEN_SV2_AUTO_SCRIPT` | Loader 在编辑器接口就绪后自动运行的脚本名，这里为 `VoiceRender`。 |
| `OPEN_SV2_VOICERENDER_HUB` | 服务端的 Remote Render 地址前缀，VoiceRender 端点在其下的 `/voicerender/`。 |
| `OPEN_SV2_VOICERENDER_TOKEN` | VoiceRender 令牌。 |

工作机只接受单轨、空白且未保存的工程。VoiceRender 把每个乐句放在空工程第 1 轨的独立音符组中（乐句开头前留 0.5 秒），按请求的声库切换该组声库，以 48 kHz 单声道 16 位导出混音并上传。队列空闲 5 分钟后服务端发出休眠，代理结束 SV2。

## 平台状态

| 平台 | 状态 |
| --- | --- |
| macOS / SV2 2.3.0 arm64 | `attach` 按可执行文件 UUID 和函数字节摘要识别宿主。已在宿主网络阻断下的已安装入口中验证：面板列出参考服务端声库，同步建立 `(Remote)` 音频轨，修改一个音符后只下载该乐句并替换同一条音频轨的音频。 |
| Windows x64 | 面板控制同步，增量下载 WAV，自动生成首份多轨 SVP 副本，支持继续另存。VoiceRender 使用受管临时目录。 |
| macOS x86_64 | 通过脚本菜单配置服务与声库，生成带混音的 SVP 副本。 |
