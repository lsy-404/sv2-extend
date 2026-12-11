# Remote Render 协议 v1

Remote Render 把 SV2 中的人声轨交给远程声库渲染，并把结果作为音频片段放回工程。渲染以乐句为单位：客户端为每个乐句计算内容键，只上传服务端还没有的乐句；修改一个音符只会重渲它所在的乐句。

所有接口使用 JSON（音频除外），以 `/v1` 为前缀。需要鉴权的服务端通过 `Authorization: Bearer <key>` 识别调用方。错误统一为 HTTP 4xx/5xx 和 `{"error": {"code", "message"}}`。

## 时间与乐句

- 时间以秒为单位，原点为工程开头；客户端用工程的时间轴把 blick 换算为秒，因此服务端不处理速度变化。
- 乐句是同一条人声轨上连续的音符：相邻音符间隔不小于 `phraseGapSeconds`（默认 0.3 秒）时断开；乐句超过 `maxSegmentSeconds` 或 `maxSegmentNotes` 时在最大的间隔处继续切分。
- 乐句的内容键 `key` 是规范化乐句内容（见下）的 64 位 FNV-1a 十六进制摘要，前缀为协议版本：`v1-<16 位十六进制>`。键只用于判断内容是否变化，不作安全用途。

## 乐句内容

```json
{
  "key": "v1-8c1f0e2a9b3d4c11",
  "voice": {"id": "ref.sine", "language": "mandarin"},
  "start": 12.5,
  "end": 15.75,
  "notes": [
    {"start": 12.5, "end": 13.0, "pitch": 62, "lyrics": "la", "phonemes": ""}
  ],
  "parameters": {
    "pitchDelta": [[12.5, 0.0], [12.8, 35.0]],
    "loudness": [[12.5, 0.0]]
  }
}
```

- `notes[].pitch` 为 MIDI 音高；`lyrics`、`phonemes` 原样取自工程。
- `parameters` 的每条曲线是 `[秒, 值]` 点列，只包含 `[start - 0.5, end + 0.5]` 内的点，值使用 SV2 参数原单位（`pitchDelta` 为音分，`loudness` 为 dB，其余为宿主定义范围）。客户端发送 `pitchDelta`、`vibratoEnv`、`loudness`、`tension`、`breathiness`、`voicing`、`gender`、`toneShift`；没有点的曲线省略。
- 规范化：对象键按字典序，数字保留至多 6 位小数，无多余空白。内容键对除 `key` 外的全部字段计算。

## 接口

### `GET /v1/info`

```json
{"protocol": 1, "voices": [{"id": "ref.sine", "name": "Reference Sine", "language": "any"}],
 "sampleRate": 48000, "phraseGapSeconds": 0.3, "maxSegmentSeconds": 12, "maxSegmentNotes": 128}
```

客户端以服务端给出的切分参数为准。

### `POST /v1/sessions`

请求 `{"project": "<工程名>"}`，返回 `{"sessionId": "..."}`。会话至少保留 1 小时未访问；过期后返回 `404 SESSION_NOT_FOUND`，客户端新建会话并重新同步。

### `PUT /v1/sessions/{sessionId}/tracks/{trackId}`

声明一条人声轨当前的全部乐句。`trackId` 由客户端选定（取主音组的 UUID，移除连字符并添加前缀 `t`）。

```json
{"segments": [{"key": "v1-8c1f0e2a9b3d4c11", "start": 12.5, "end": 15.75}]}
```

返回 `{"missing": ["v1-..."], "ready": [<就绪描述>]}`：`missing` 是服务端没有内容、需要上传的键；`ready` 是已渲染完成的乐句。不在本次列表中的键对该轨失效，未完成的渲染被取消。

### `POST /v1/sessions/{sessionId}/segments`

上传乐句内容并排队渲染。请求 `{"trackId": "...", "segments": [<乐句内容>...]}`，单次请求体不超过 64 KiB；客户端分批上传。返回 `{"accepted": ["v1-..."], "rejected": [{"key", "code", "message"}]}`。服务端校验 `key` 与内容一致，不一致时以 `KEY_MISMATCH` 拒绝。

### `GET /v1/sessions/{sessionId}/events?after=<seq>&wait=<秒>`

长轮询渲染事件。`wait` 不超过 5 秒；没有新事件时到时返回空列表。

```json
{"seq": 42, "events": [
  {"seq": 41, "type": "progress", "trackId": "...", "key": "v1-...", "progress": 0.5},
  {"seq": 42, "type": "ready", "trackId": "...", "key": "v1-...",
   "audio": {"url": "/v1/audio/v1-....wav", "offset": -0.1, "duration": 3.45,
             "sampleRate": 48000, "channels": 1}}
]}
```

- `ready` 的 `audio.offset` 是音频第一帧相对乐句 `start` 的秒数（带预留时为负），客户端把片段放在 `start + offset`。
- `failed` 事件带 `error: {code, message}`；该乐句不再阻塞音频更新，内容再次变化时重试。
- `seq` 单调递增；客户端从上次收到的 `seq` 继续。

### `GET /v1/audio/{key}.wav`

返回 PCM WAV（16/24 位或 32 位浮点，单声道或立体声）。同一个键的音频内容不变，可长期缓存。`url` 可以是相对路径或绝对 HTTPS 地址。

## 客户端行为

1. 读取 `/v1/info`，建立会话。
2. 周期性读取工程：每条人声轨切分乐句并计算键；与上次声明相同的轨跳过。
3. 对变化的轨 `PUT` 乐句列表，上传 `missing` 的内容。
4. 长轮询事件；对每个 `ready` 下载音频到缓存目录。在支持原位导入的宿主中，一条人声轨的当前乐句都有音频（或已失败、等待超过 15 秒）后，把它们混成一个文件，替换该人声轨对应音频轨的音频；被替换和已删除乐句的旧音频在此时移除。
5. 工程副本模式在所有当前乐句和音轨均完成后，核对磁盘 SVP 的音符及速度，将每条混音作为独立音轨写入副本。源文件和已交付副本引用的混音保持不变。
6. 缓存目录为 `<工程文件名>.remote-render/`；未保存的工程使用扩展数据目录。缓存文件名为 `<key>.wav`，已存在时不重复下载。
