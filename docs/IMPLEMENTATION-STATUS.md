# 实现状态

下表中 macOS 历史验证使用 SV2 2.3.0 arm64；新共享声库清单、导出与独占租约互斥保护及导航 selector 尚未在 macOS 宿主执行。

| 功能 | 验证范围 |
| --- | --- |
| Loader 与数据目录 | Finder 打开时显示原版名称和图标，带参数启动时保留 PID，支持数据迁移及冲突处理 |
| 插件 API | Core/MCP 模块归属、SDK288 ABI、命名空间存储 |
| 实时编辑 | 音符音高和 pitchDelta 写入、读回、过期 guard、恢复原值 |
| 声库 | 读取、切换和身份读回 |
| Lua/JS | 官方脚本入口、声库操作、WAV 导出 |
| 导出 | 格式、完成状态、取消、已有输出处理 |
| 音频轨 | macOS arm64 已安装入口、宿主断网下验证 Remote Render 面板列出远程声库、建立音频轨及单乐句增量替换。Windows x64 增加面板启停和另存，Intel Mac 由脚本配置服务。两端生成带混音轨的 SVP 副本。已用参考服务和正式 Loader 离线验证混音与副本生成，待验证双端真实宿主试听 |
| 设置 | 主开关、函数权限、MCP 工具和监听生命周期 |
| 宿主组件面板 | macOS arm64 与 Windows x64 使用 SV 组件；Windows 安装版的点击、入口恢复及重启持久化已验证；macOS 已完成真实宿主中的程序化设置、布局与生命周期检查，截图及物理鼠标交互未验 |
| 网络控制 | 分传输路径验证，详见 NETWORK-STATUS.md |
| Windows | 官方 2.3.0 隔离宿主已验证原生分类和面板、MCP、官方 Lua/JS、音符与 pitch、声库选择及 WAV 混音导出；已验证原生取消及限定范围内的动态断网和恢复联网 |

接口和测试命令见 VOICE-VALIDATION.md、PITCH-VALIDATION.md、EXPORT-API.txt、CROSS-PLATFORM.md。
