# Remote Render

Remote Render 把 SV2 人声轨交给远程声库渲染，结果以音频轨放回工程。渲染以乐句为单位增量进行：修改一个音符只重渲它所在的乐句，删除的乐句从音频中移除。

## 组成

- `PROTOCOL.md`：客户端与渲染服务端之间的 HTTP 协议。
- `remote_render.lua`、`remote_render_core.lua`：官方 Lua 脚本端。Extend Loader 安装后出现在“脚本 → SV2 Extend → Remote Render”。
- Loader 内的 Remote Render 面板（`loader/macos/remote_render_panel.m`）：服务端设置、可用声库与同步状态。
- `server/reference_server.py`：只依赖 Python 标准库的参考服务端，内置 `ref.sine` 正弦声音，用于联调。
- `voicerender.lua`：VoiceRender 脚本。装有 SV2 和声库的机器由唤醒代理按需启动 SV2，脚本向服务端上报本机声库，逐个领取乐句，用 SV2 渲染并导出 WAV 后上传。脚本菜单中名为 VoiceRender，只在唤醒代理设置的环境中运行。

## 使用

```sh
python3 plugins/remote-render/server/reference_server.py --port 8790
```

在 SV2 右侧工具栏打开 Remote Render 面板，填写服务端地址和可选的访问令牌，面板会读取服务端的 `/v1/info` 并列出可用声库，在“声库”中选择一个，然后点“开始同步”（也可以从“脚本 → SV2 Extend → Remote Render”启动）。同步运行时面板显示当前声库、轨道数和已放置的乐句数；同步持续到“中止所有正在运行的脚本”。更换声库或服务端会在下一轮扫描时生效，换声库会重渲全部乐句。

每条有音符的人声轨对应一条名为 `<轨名> (Remote)` 的音频轨，它的音频是该轨全部已渲染乐句的混音。乐句被修改时，旧音频保留到新乐句渲染完成（最长等待 15 秒），再整体替换；替换不写入撤销记录。

访问令牌与其他面板设置一样以明文保存在 Loader 数据目录的 `preferences/extend-ui.json`。

渲染结果缓存在工程文件旁的 `<工程名>.remote-render/`，未保存的工程使用 Loader 数据目录下的 `plugin-data/remote-render/`。音频轨引用这些文件，移动工程时需一并带上。

## Lua Extend 音频接口

| 方法 | 说明 |
| --- | --- |
| `Extend.audio.fetch({url, headers, directory, name}, cb)` | 下载 WAV 到 `directory/name.wav`，已存在时直接返回；8 MiB、8 秒上限。 |
| `Extend.audio.compose({output, sampleRate, clips, prune, keep}, cb)` | 把 `clips`（`{path, at}`，`at` 为秒）混成一个 32 位浮点 WAV；所有片段采样率须与 `sampleRate` 一致。给出 `prune` 时，输出文件名须以 `<prune>-` 开头，完成后删除同目录其他 `<prune>-*.wav`，`keep` 指定的文件除外。 |
| `Extend.audio.attach({path, trackIndex})` | 同步调用。`trackIndex` 为 0 时用宿主自己的导入流程新建音频轨（一条撤销记录）；否则替换该音频轨的文件（不写撤销记录）。返回 `{trackIndex, created, duration}`。 |
| `Extend.audio.upload({url, path, method, headers, deleteAfter}, cb)` | 以 `PUT`（默认）或 `POST` 上传一个 WAV（16 MiB 以内）；`deleteAfter` 为 true 时上传成功后删除本地文件。返回 `{status, body}`。 |
| `Extend.audio.attachable()` | 当前宿主是否支持 `attach`。 |

三个方法各有独立的功能开关（Lua Extend 设置中的“音频轨”）。脚本通过 `Extend.request('remote.config')` 读取面板设置和所选声库，通过 `remote.status` 上报同步状态。

## VoiceRender

托管服务端在 Cloudflare 上接收客户端请求，把乐句排队交给 VoiceRender。VoiceRender 机器上的唤醒代理与服务端保持一条 WebSocket；有乐句排队而 VoiceRender 未在领取时，服务端发出唤醒，代理以 `LOADER_PROBE_BLOCK_HOST_AT_START=1`（SV2 自身断网，插件请求不受影响）和下列环境启动 Extend Loader：

| 变量 | 含义 |
| --- | --- |
| `OPEN_SV2_AUTO_SCRIPT` | Loader 在编辑器接口就绪后自动运行的脚本名，这里为 `VoiceRender`。 |
| `OPEN_SV2_VOICERENDER_HUB` | 服务端的 Remote Render 地址前缀，VoiceRender 端点在其下的 `/voicerender/`。 |
| `OPEN_SV2_VOICERENDER_TOKEN` | VoiceRender 令牌。 |

VoiceRender 把每个乐句放在空工程第 1 轨的独立音符组中（乐句开头前留 0.5 秒），按请求的声库切换该组声库，以 48 kHz 单声道 16 位导出混音并上传。队列空闲 5 分钟后服务端发出休眠，代理结束 SV2。

## 平台状态

| 平台 | 状态 |
| --- | --- |
| macOS / SV2 2.3.0 arm64 | `attach` 按可执行文件 UUID 和函数字节摘要识别宿主。已在宿主网络阻断下的已安装入口中验证：面板列出参考服务端声库，同步建立 `(Remote)` 音频轨，修改一个音符后只下载该乐句并替换同一条音频轨的音频。 |
| Windows x64 | 在 Remote Render 面板中选择服务与声库，运行同名 Lua 脚本。增量下载乐句，混音文件写到工程旁的 `<工程名>.remote-render` 目录，未保存工程使用当前配置的 `plugin-data/remote-render`。面板显示最新 WAV 的路径。可在编辑器中导入这个文件，当前版本不自动回填或清除历史混音。VoiceRender 使用受管临时目录中的导出文件。 |
