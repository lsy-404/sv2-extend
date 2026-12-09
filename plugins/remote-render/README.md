# Remote Render

Remote Render 把 SV2 人声轨交给远程声库渲染，结果以音频轨放回工程。渲染以乐句为单位增量进行：修改一个音符只重渲它所在的乐句，删除的乐句从音频中移除。

## 组成

- `PROTOCOL.md`：客户端与渲染服务端之间的 HTTP 协议。
- `remote_render.lua`、`remote_render_core.lua`：官方 Lua 脚本端。Extend Loader 安装后出现在“脚本 → SV2 Extend → Remote Render”。
- `server/reference_server.py`：只依赖 Python 标准库的参考服务端，内置 `ref.sine` 正弦声音，用于联调。

## 使用

```sh
python3 plugins/remote-render/server/reference_server.py --port 8790
```

在 SV2 中运行 Remote Render，输入服务端地址和可选的访问令牌。脚本持续运行，直到“中止所有正在运行的脚本”。每条有音符的人声轨对应一条名为 `<轨名> (Remote)` 的音频轨；它的音频是该轨全部已渲染乐句的混音，乐句更新时整体替换，替换不写入撤销记录。

渲染结果缓存在工程文件旁的 `<工程名>.remote-render/`，未保存的工程使用 Loader 数据目录下的 `plugin-data/remote-render/`。音频轨引用这些文件，移动工程时需一并带上。

## Lua Extend 音频接口

| 方法 | 说明 |
| --- | --- |
| `Extend.audio.fetch({url, headers, directory, name}, cb)` | 下载 WAV 到 `directory/name.wav`，已存在时直接返回；8 MiB、8 秒上限。 |
| `Extend.audio.compose({output, sampleRate, clips, remove}, cb)` | 把 `clips`（`{path, at}`，`at` 为秒）混成一个 32 位浮点 WAV；所有片段采样率须与 `sampleRate` 一致；完成后删除 `remove` 中同目录的旧文件。 |
| `Extend.audio.attach({path, trackIndex})` | 同步调用。`trackIndex` 为 0 时用宿主自己的导入流程新建音频轨（一条撤销记录）；否则替换该音频轨的文件（不写撤销记录）。返回 `{trackIndex, created, duration}`。 |
| `Extend.audio.attachable()` | 当前宿主是否支持 `attach`。 |

三个方法各有独立的功能开关（Lua Extend 设置中的“音频轨”）。

## 平台状态

| 平台 | 状态 |
| --- | --- |
| macOS / SV2 2.3.0 arm64 | `attach` 按可执行文件 UUID 和函数字节摘要识别宿主；已安装入口启动时报告 `audio-native-ready`。宿主内的放置与增量替换尚未完成端到端验证。 |
| Windows | `fetch`、`compose` 不依赖平台；`attach` 尚未实现。 |
