# LuluBot Server–Client 架构拆分设计

> 状态：已落地并完成 Go 单二进制重构（2026-12）。服务端、CLI、MCP stdio 兜底、钩子上报与内嵌 Tailscale 节点均统一收敛到 Go 单二进制 `lulubot`（`server/`）；Swift 侧仅保留客户端库与 Mac / iOS 原生应用。
> 参照对象：`herdr-core` / `herdr`、`rex-server` / `rex`。

---

## 1. 背景与目标

### 1.1 现状问题

LuluBot.app 实际上是一个「伪装成 GUI 的 server」：

- **业务编排全在 GUI 进程**：`AppState` 及其扩展（约 3.6k 行，`@MainActor`）承担了 herdr 事件跟随、任务生命周期（投递 / 提醒 / 完成 / 失败 / 转交）、定时任务循环、飞书长连接、群聊投递、卡片同步。⌘Q 只能收起窗口、常驻菜单栏，本质是因为 App 一退就没人推进任务。
- **跨进程通信只能在本机**：`~/.lulubot/*.json` + 文件锁 + `DistributedNotificationCenter`（`storeChanged` / `systemActionRequest` / activity / menubar），`lulubot-mcp` 直接读写 `BotStore`。移动端、远程机器无法接入。
- **macOS 绑定**：编排逻辑与 AppKit 进程绑在一起，无法在 Linux 上运行。

### 1.2 目标

1. 拆出常驻守护进程 **`lulubot-server`**，成为 `~/.lulubot` 数据的**唯一写者**与全部业务编排的宿主。
2. Mac App、CLI（**`lulubot`**）、`lulubot-mcp`、后续移动端都是 server 的**客户端**，通过同一套协议通信。
3. server 可在 **macOS 与 Linux** 上运行（herdr 与各 Agent 均有 Linux 版本）；客户端可以与 server 不在同一台机器。
4. 继续使用 **Swift**：模型在 server / Mac / iOS 三端共用一份 Codable 定义。

### 1.3 非目标（本轮不做）

- 移动端 App 本身、推送（APNs）、多用户 / 多租户。
- 更换 herdr-core 或改变 Bot 运行时语义（任务、回复、turn 兜底等契约保持不变）。
- 数据存储格式迁移（早期非目标；阶段 A 已迁移为单库 SQLite WAL，见 8.5）。

---

## 2. 目标架构

```
                  ┌──────────────── lulubot-server（macOS / Linux 常驻）────────────────┐
                  │ BotEngine：BotStore · herdr 运行时 · 任务生命周期 · 定时任务 · 飞书 IM │
                  │           群聊 · 卡片 · 子 Agent · 附件存取 · 事件总线               │
                  └───────▲──────────────▲──────────────▲──────────────────▲──────────┘
                     本机 unix socket / 远程 WebSocket（同一套协议，SwiftNIO）
                          │              │              │                  │
                   LuluBot.app      lulubot CLI     lulubot-mcp        移动端（后续）
                （UI + Mac 能力提供者）（脚本 / 调试）（reply / post 等）
                                                        ▲
                                                herdr 会话内的 Agent
```

### 2.1 当前模块与产物划分（Go Server 落地后）

| 模块 / 产物 | 语言与平台 | 职责 |
| --- | --- | --- |
| `lulubot`（`server/`） | Go 1.27（macOS / Linux 静态单二进制） | 唯一后端与命令行二进制：常驻服务 `lulubot server`（业务引擎、herdr 运行时、任务生命周期、定时任务、飞书 IM、卡片、本机 Streamable HTTP MCP、制品 HTTP 托管、语音转文字提供商（DeepSeek / Magpie）、内嵌 `tsnet` Tailscale 节点）、CLI（`status` / `tasks` / `send` / `settings` / `bot` / `agent` / `chat` / `surface` / `subagent` / `group` / `schedule` / `tailnet` / `artifact` / `transcribe` / `reload` / `refresh` / `stop`）、外部 Agent 集成子命令（`mcp serve` / `hook` / `statusline`） |
| `LuluBotCore` | Swift（macOS / iOS） | 客户端共享模型（含纯客户端 IM 模型 `IMChannelKey` / `IMConnectionState` / `IMTestResult` / `IMChannelConfig`）、只读 `BotStore`、音频 / 排版等纯逻辑 |
| `LuluBotKit` | Swift（macOS / iOS） | 跨语言 Protocol v11 JSON-RPC 编解码、SwiftNIO 传输（Unix Socket NDJSON + WebSocket `/v1`）与 `EngineClient`（拉起 / 替换 `Contents/Helpers/lulubot server`、断线重连与游标补发） |
| `LuluBotClient` | Swift（macOS / iOS） | 两端共用的状态镜像 `EngineMirror`、连接会话 `EngineSession`、草稿与远程文件缓存 |
| `LuluBotDesign` | Swift（macOS / iOS） | 两端共用的 SwiftUI 设计系统、对话行模型与 A2UI 卡片渲染 |
| `LuluBot`（App） | Swift（macOS） | 原生桌面 UI、草稿与上下文采集、快捷键、窗口、通知展示、Mac 系统能力提供者 |
| `LuluBotMenuBar` | Swift（macOS） | 独立 `.accessory` 菜单栏 Helper（`Contents/Helpers/LuluBotMenuBar.app`） |
| `LuluBotiOS` | Swift（iOS） | 原生 iOS 客户端（内置 `Tools/tailnet/mobile` 编译的 `LuluBotTailnet.xcframework`） |

### 2.2 打包

- macOS：`scripts/build-app.sh` 仅由 Swift 构建 `LuluBot` 与 `lulubot-menubar`，由 Go（`CGO_ENABLED=0`）构建单个 `Contents/Helpers/lulubot`；App 启动时自动拉起 `Contents/Helpers/lulubot server`，不再附带旧的 `lulubot-server` / `lulubot-mcp` / `lulubot-tailnet`。
- Linux：`scripts/linux/build.sh <amd64|arm64>` 直接用 Go 交叉编译纯静态单二进制 `dist/linux-<arch>/lulubot`（摆脱 Swift Static Linux SDK），CI 见 `.github/workflows/linux.yml`，部署见 `docs/deploy-linux.md`。

---

## 3. 职责划分

### 3.1 AppState 逐块归属

| 现位置 | 内容 | 归属 |
| --- | --- | --- |
| `AppState` 启动段 | `store.bootstrap`、`ensureLead`、`prepareWorkspace` 补齐 | server |
| `AppState.startFollowingEvents` / `refreshBotStates` / `refreshSubagents` | herdr 事件跟随、全量恢复、状态与子 Agent 快照、会话标题 | server（结果以事件推给客户端） |
| `AppState+Dispatch` | 投递、插话、提醒、`settlePendingTasks`、`completeRepliedTasks`、失败、转交、过程步骤 | server |
| `AppState+Dispatch` | `answerBlocked` / `respondToPermission` / `submitSurfaceAction` / `dismissSurface` | server 提供方法，客户端调用 |
| `AppState+Dispatch.dispatchDraft` | 草稿 → 任务的组装（附件、引用、提及） | 客户端组装请求，server `tasks.dispatch` 落盘并投递 |
| `AppState+Group` | 群聊增删改、群消息投递、群会话停止 | server；侧栏顺序也归 server（跨端一致） |
| `AppState+Schedule` | 定时循环、到点触发、提醒去重、独立后台会话状态 | server |
| `AppState+IM` | 飞书渠道启停、收消息、回传回复 / 失败、卡片同步与回调 | server |
| `AppState` Bot / Agent / 设置的增删改 | `createBot` / `deleteBot` / `resetBotContext` / `switchBotAgent` / `updateServerSettings` … | server 提供方法 |
| `AppState+DraftAndContext` | 草稿、内联标签、上下文采集、截图、剪贴板 | 客户端（Mac） |
| `AppState+Rex`、打开终端 | 在 Rex / 终端中 attach 会话 | 客户端（仅当 server 在本机时可用，server 返回 attach 所需的会话名与 hc 路径） |
| 快捷键、窗口材质、置顶、选中 Bot、字号 | UI 偏好 | 客户端（UserDefaults） |
| `BotConversationModel` | 后台预编译对话 | 客户端（输入改为 server 推送的任务） |
| `AppNotificationService` | 系统通知 | 客户端：server 发 `notify` 事件，客户端决定是否展示 |
| `processPendingSystemActions` | 执行 Mac 系统能力 | 客户端（Mac 能力提供者，见第 6 节） |

### 3.2 BotEngine

- `BotEngine` 是 server 内的单一 `actor`，持有内存状态（bots / agents / tasks / surfaces / schedules / groups / statuses / activities / subagents / imStatuses），所有变更串行执行、落盘后发事件。
- 现有 `BotDispatcher`、`BotCollaboration`、`SubagentCoordinator`、`HerdrCoreRuntime` 作为其内部协作者保留，不改语义。
- 只依赖 Foundation（及 SwiftNIO / 现有 SwiftPM 依赖），禁止 `DistributedNotificationCenter`、AppKit、CoreGraphics、`Bundle.main` 等 Apple 专有 API；CI 增加 Linux 编译校验。

---

## 4. 协议

### 4.1 传输

- **本机**：unix domain socket `~/.lulubot/run/server.sock`（权限 `0600`）。
- **远程**：WebSocket（`ws://<host>:<port>/v1`，默认关闭，`lulubot-server --listen` 显式开启），建议放在 Tailscale 等私网后；TLS 由反向代理负责，不在 server 内实现。
- 两种传输承载**完全相同**的消息；SwiftNIO 实现，不使用 Network.framework。
- 帧格式：unix socket 上为换行分隔的 JSON（NDJSON），WebSocket 上一帧一条 JSON。

### 4.2 消息

JSON-RPC 2.0 风格：

```jsonc
// 请求 / 响应
{"id": 7, "method": "tasks.dispatch", "params": {...}}
{"id": 7, "result": {...}}
{"id": 7, "error": {"code": "bot_not_found", "message": "..."}}
// 服务端事件（无 id）
{"event": "task.updated", "seq": 1024, "data": {...}}
// 服务端反向请求（Mac 能力，见第 6 节）
{"id": "s-31", "method": "mac.invoke", "params": {...}}
```

### 4.3 握手、快照与增量

1. 客户端连上后先发 `hello`：`{protocol: 1, build, client: "mac" | "cli" | "mcp" | "ios", capabilities: ["mac.system"], token?}`。
2. server 回复 `{protocol, build, serverId}`；协议主版本不一致直接拒绝并给出原因。
3. 客户端 `state.snapshot` 拿全量（bots / agents / groups / tasks 最近 N 条 / surfaces / schedules / statuses / activities / subagents / imStatuses / serverSettings），快照附带当前 `seq`。
4. `events.subscribe {since: seq}` 之后接收增量；server 保留最近一段事件环形缓冲，断线重连时 `since` 落在缓冲内则补发，否则返回 `resync_required`，客户端重新拉快照。

### 4.4 方法（首批，按领域分组）

| 领域 | 方法 |
| --- | --- |
| 连接 | `hello`、`state.snapshot`、`events.subscribe` |
| Bot / Agent | `bots.create` / `update` / `delete` / `resetContext` / `switchAgent` / `makeLead`，`agents.update` / `remove`，`skills.list` |
| 任务 | `tasks.dispatch`、`tasks.followUp`、`tasks.cancel`、`tasks.retry`、`tasks.history {botId, before, limit}` |
| 交互 | `bots.answerBlocked`、`bots.respondPermission`、`surfaces.submit`、`surfaces.dismiss` |
| 群聊 | `groups.create` / `rename` / `delete` / `removeMember`、`groups.dispatch`、`setConversationPinned` |
| 定时任务 | `schedules.list` / `create` / `update` / `delete` / `runNow` / `toggle` |
| IM | `im.update` / `remove` / `test` |
| 子 Agent | `subagents.list` / `stop`、`sessions.attachInfo` |
| 附件 | `files.upload`（分块）、`files.get`（按 id / server 端路径，分块） |
| 设置 | `settings.get` / `update` |
| MCP 专用 | `mcp.reply`、`mcp.post`、`mcp.renderCard`、`mcp.sendMessage`、`mcp.updateProfile`、`mcp.schedule.*`、`mcp.subagent.*`、`hook.activity` |
| 服务 | `server.status`、`server.stop` |

### 4.5 事件

`bots.changed`、`agents.changed`、`groups.changed`、`rail.changed`、`task.updated`（整条任务）、`task.steps`（仅追加的步骤）、`status.changed`（herdr 运行态）、`activity.changed`、`subagents.changed`、`surface.updated`、`schedule.changed`、`scheduleSession.changed`、`im.status`、`settings.changed`、`session.title`、`notify`（`reply` / `taskFailed` / `blocked` / `question` / `scheduleSessionBlocked` / `scheduleSessionError` …，与现有 `AppNotificationService` 的种类一一对应）。

### 4.6 鉴权

- unix socket：依赖文件权限，免 token。
- WebSocket：首次配对由 `lulubot server pair` 生成一次性配对码，客户端换取长期 token（存 `~/.lulubot/server/tokens.json`，可吊销）；`hello` 携带 token。

### 4.7 附件与路径

- 客户端**一律不直接读写 `~/.lulubot`**。任务里的附件、内联图片、Bot 头像、生成的文件以 server 端路径记录，客户端经 `files.get` 拉取并本地缓存；发送附件先 `files.upload` 拿到 server 端路径再随 `tasks.dispatch` 提交。
- 本机连接时可走快速路径：`hello` 返回 `sameHost: true`（比较 `serverId` 与本机记录），客户端可直接按路径读取，省去拷贝——这是性能优化而非契约，关闭后功能不受影响。

---

## 5. 生命周期

- **拉起**：App 启动时用 `lulubot server start`（幂等，已在运行则直接返回）启动 `lulubot-server`，随后连接 socket。server 自己负责拉起 / 跟随 herdr-core（现在 App 做的那部分迁过去）。
- **退出语义**（对应 AGENTS.md 3.1 两级退出）：
  - ⌘Q / 程序坞退出：仍然收起窗口、回到菜单栏常驻（Mac 能力提供者与通知展示依赖 App 在线，见第 6 节），server 与 Bot 不受影响。
  - 菜单栏「退出鹿鹿」：App 调 `server.stop`，server 停止 IM / 定时任务后执行 `hc server stop`，再退出。
  - App 崩溃：server 与 Bot 不受影响，App 重启后重连并拉快照。
- **server 重启恢复**：内存中的定时器（如 `turnSettleChecks`）不持久化，启动时按现有契约执行全量 `refreshBotStates` / `refreshSubagents`，由任务记录与 herdr turn 重新判定（与现在 App 重启的恢复路径一致）。
- **版本升级**：沿用 `lulubot_build` 思路。App 连接后发现 server `build` 与自身不一致时，调 `server.stop` 并重新拉起新版本；herdr 中的 Bot 会话不受影响，会话里的旧 `lulubot-mcp` 按现有规则在空闲投递前换新。
- **Linux**：由用户通过 systemd user service 或手动启动；Mac App 以远程方式连接。

---

## 6. Mac 能力提供者

- 日历、提醒事项、备忘录、快捷指令、剪贴板、打开应用等依赖签名 App 的 TCC 授权，只能在 Mac App 内执行。
- Mac App 在 `hello` 中声明 `capabilities: ["mac.system"]`，server 记录当前在线的提供者。
- `lulubot-mcp` 调用 Mac 工具时 → server → 反向请求 `mac.invoke` 给提供者 → 结果原路返回；无提供者在线时立即返回「Mac 端未连接」错误（替代现在的文件桥 + 60 秒超时）。
- 多台 Mac 同时在线时，路由到最近一次活跃的提供者；server 在 Linux 上时同理。
- 替换掉 `SystemActionBridge` 的文件 + `DistributedNotificationCenter` 实现。

---

## 7. 数据与并发

- server 是 `~/.lulubot` 的唯一写者，内存镜像与单库 SQLite `state/lulubot.db` 为准、写盘为持久化；所有任务写经 `BEGIN IMMEDIATE` 单写连接（单任务更新与 200 条归档在同一事务），读经 `mode=ro` 只读连接池，不再有 MCP 进程或客户端直写 `BotStore` 的跨进程文件锁。
- MCP 工具在 server 内执行，写入后经事件刷新并推给客户端；`lulubot` CLI 的离线命令直接打开同一 SQLite 存储（绝不重建派生 `board.jsonl`），`lulubot server` 在 `store.Open` 后显式调用 `SyncAllBoards`。
- 钩子活动（`progress-hook.sh` → `lulubot-mcp hook`）上报给 server（`hook` 请求）；入口脚本仍只依赖 `/bin/sh` 与 `cat`，server 不可达时静默放行（钩子失败绝不影响 Agent 执行）。
- 持久化模型新增字段继续一律可缺省解码。

---

## 8. 分阶段计划

| 阶段 | 内容 | 验收 |
| --- | --- | --- |
| **0. 抽引擎** | 新增 `LuluBotServer`，把 `AppState` 中归属 server 的逻辑下沉为 `BotEngine`，App 进程内直接调用，`AppState` 只镜像引擎事件；补齐引擎单测 | 行为零变化；`swift test` 全绿 |
| **1. 起 server** | `lulubot-server` 托管 `BotEngine`；unix socket（先用 Network.framework）+ 协议 + 快照 / 增量（重连即重拉快照）；App 改为客户端；App 负责拉起与版本替换 | App 崩溃 / 强杀不影响任务推进与 IM、定时任务；重连后状态一致；真机验收全部 UI 路径 |
| **2. MCP 与 CLI** | `lulubot-mcp` 与钩子改走 API；Mac 能力提供者（`mac.invoke` 反向调用）替换文件桥；移除 `DistributedNotificationCenter`；`lulubot` CLI | 全部 MCP 工具与钩子回归；`lulubot status` / `send` 可用 |
| **3. 远程与 Linux** | WebSocket 监听、配对鉴权、事件补发、附件 `files.*`；传输层换 SwiftNIO；去掉 Core / IM / Server 中的 Apple 专有依赖（CryptoKit、`OSAllocatedUnfairLock`、`DistributedNotificationCenter`、CoreGraphics / ImageIO 界面辅助）并拆出 `LuluBotKit`；飞书长连接换 SwiftNIO WebSocket；Linux 静态构建、CI 编译校验与部署文档 | Linux 上跑 server + herdr + Agent，Mac App 远程连接完成一轮完整对话、IM、定时任务 |
| 4. 移动端 | 基于 `LuluBotKit` 的 iOS 客户端 | 另行设计 |

### 8.1 阶段 2 落地说明

- **客户端分两类**（`hello` 带 `client`）：`app` 拉快照、收事件、提供 Mac 系统能力，可拉起 / 替换 server；`tool`（`lulubot-mcp`、钩子、`lulubot` CLI）只发请求，不拉起也不替换 server，握手被拒即停止。
- **MCP 工具整体搬进 server**（`LuluBotServer/MCPToolbox.swift`）：`lulubot-mcp serve` 把父进程链上的工作目录与 `LULUBOT_BOT_ID` 发给 server 识别调用方（`mcpSession`），拿到工具清单后只做 stdio 协议转换，`tools/call` 转成 `mcpCall`；工具在后台任务中执行，不占 server 主线程。
- **Mac 系统能力**：server 以 `invoke` 帧转给最近连上的 App，App 以 `macResult` 回传；App 不在线立即报错，60 秒无应答超时。替换了 `~/.lulubot/bridge/` 文件 + 分布式通知的实现。
- **进程间不再用 `DistributedNotificationCenter`**：`storeChanged`、`activityChanged`、`systemActionRequest` 均已移除；App 与菜单栏 Helper 之间的界面通道保持不变。
- **协议形态**：沿用第 1 阶段的 Codable 枚举（`EngineRequest` / `EngineReply` / `ServerFrame`），JSON-RPC 风格的方法名留到第 3 阶段接入 WebSocket 时再定；协议版本升为 2。
- 旧的 `agy-hook` 兼容入口已删除。

### 8.2 阶段 3 落地说明

- **传输**：`LuluBotKit/FrameTransport.swift` 基于 SwiftNIO，同一套 `FrameConnection` 承载 unix socket（一行一个 JSON）与 WebSocket（`/v1`，一帧一个 JSON），收帧与断开在主线程按序回调；Network.framework 已移除。非升级的 HTTP 请求回 426。
- **协议 v3**：消息仍是 Codable 枚举（未改成 JSON-RPC 方法名，iOS 客户端同样基于 `LuluBotKit`，没有必要）。远程连接未握手前的任何请求都会被拒并断开。
- **事件补发**：事件帧带 `seq`，server 以 `EventLog`（8 MB 字节预算的已编码帧）保留最近事件；`snapshot` 应答附 `EventCursor{epoch, seq}`，重连先发 `resume(cursor)`，补不上（server 重启或已丢弃）再拉快照。快照 / 补发与订阅在主线程同步完成，不漏不重。
- **文件**：`readFile(path, offset, length)` 分块读 server 上的文件；`uploadFile` 分块上传到 `~/.lulubot/uploads/<id>/`（server 启动清空），附件标为临时文件，投递时由 `BotStore` 拷进 inbox 并按 `attachmentKey` 改写内联标签路径。
- **鉴权**：第 4.6 节的配对 / 令牌方案暂不做，远程连接不鉴权，安全依赖只监听 Tailscale 等私网地址；以后需要时在 `hello` 上加凭据即可。
- **Linux**：Core / IM / Kit / Server 去掉 CryptoKit（自带 MD5）、`OSAllocatedUnfairLock`、CoreGraphics / ImageIO、`proc_pidinfo`（改读 `/proc`）；A2UI 官方库依赖 Combine，只在 macOS 引入，Linux 上 `render` 只校验根组件；Markdown 富文本与链接识别仅供 App，Linux 上不编译。飞书长连接沿用 `URLSessionWebSocketTask`（FoundationNetworking），未换 NIO。
- **构建**：早期阶段 3 使用 Swift Static Linux SDK；现已由阶段 4 的 Go 单二进制替代（见 8.3）。
- **App 远程模式**：见 AGENTS.md 3.1；远程会话的终端 attach 需 ssh 到服务器执行 `hc attach`（第 9 节第 5 条的结论）。

### 8.3 Go 单二进制服务端重构（Protocol v9，已完成）

- **跨语言显式协议（Protocol v9）**：线协议升级为显式 JSON-RPC 风格（`{"id", "method", "params"}` / `{"id", "result" | "error"}` / `{"event", "seq", "data"}` / `{"invoke": ...}`，RFC3339 时间 + Base64 二进制），支持 55/55 RPC 方法与未知事件静默降级。
- **单二进制 `lulubot`**：`server/`（Go 1.27）完整实现 `BotEngine`、Unix Socket / WebSocket / 制品 HTTP（网页严格 CSP 沙箱与媒体 Range）、Streamable HTTP MCP 与 stdio 兜底、工作区注入（注入当前 `os.Executable()` 的 `mcp serve` / `hook` / `statusline`）、飞书长连接与卡片回调、语音转文字提供商、macOS 钥匙串 / Linux `0600` 文件密钥存储与进程内直嵌 Tailscale `tsnet` 节点。
- **Swift 侧瘦身**：移除 `LuluBotServer` / `LuluBotServerMain` / `LuluBotIM` / `LuluBotMCP` / `LuluBotCLI` 及其测试 target；纯客户端仍需的 `IMChannelKey` / `IMConnectionState` / `IMTestResult` 迁入 `LuluBotCore/Models/IMModels.swift`。
- **App 升级替换**：`EngineProtocol.bundledServerURL` 优先定位 `Contents/Helpers/lulubot`（开发态兼容 `LULUBOT_SERVER_BIN` 与同级目录），`EngineClient` 以 `lulubot server` 拉起，并通过精确文件 `size-mtime` 的 `buildId` 与 Go 端 `currentBuildID()` 对齐升级替换。

### 8.4 配置与状态分层及 Protocol v11（已完成）

- **目录分层**：`~/.lulubot/config/` 放低频配置（`server.json`、`agents.json`、`mcps.json`，非 macOS 或 `--secrets-store=file` 时还有权限 `0600` 的 `secrets.json`）；`state/` 以 8.5 的 `state/lulubot.db` 单库保存业务实体与持久状态，`state/schema.json` 为 `{"version":3,"storage":"sqlite"}` 标记（旧 JSON 遗留文件在一次性迁移后可清理，`groups.json` 旧数据保留）；`run/` 仅放 socket、进程锁与 MCP 令牌（Bot 实时活动仅存引擎内存，不再建 `activity/` 目录也不落盘）；`shared/` 只保留 `shared/skills/`。`state/features.json` 已彻底移除。
- **Protocol v10**：服务端线协议中的 `FeatureSettings` 精简为 `ServerSettings`（`enableRemoteAccess`、`barkPushEnabled`、语音转文字提供商 `speechToTextProvider` 与 DeepSeek/Magpie 扩展配置 `deepseekEnabled` / `deepseekBaseURL` / `magpieEnabled` / `magpieBaseURL`），RPC 方法 `updateServerSettings`、事件 `serverSettings`、快照字段 `serverSettings`；不向后兼容 v9。
- **客户端本地偏好**：语言、字号、主窗口快捷键、通知跳转目标、划词/截图/附件开关与 Mac 能力提供者开关迁入 `ClientPreferences`，由 `ClientPreferencesStore` 以单 key JSON 写入各端 `UserDefaults`（key `LuluBotClientPreferences`），经 `mentionCatalog(preferences:)` 参与 @ 能力目录；界面语言在客户端本地生效，不再从 server 同步。`BarkPushSettingsSection` 的开关走 `ServerSettings`，推送地址与加密密钥走 `secretStatus` / `setSecret` 且不回显明文。
- **密钥收口**：白名单新增 `BARK_PUSH_URL`、`BARK_ENCRYPTION_KEY`，与 `DEEPSEEK_API_KEY` 一致采用环境变量优先、其次钥匙串 / `0600` 文件存储；Bark 推送与 `testBarkPush` 未传 override 时从已保存密钥回退。
- **多服状态对齐**：`ServerIdentifier.local` 作为本机默认标识；Mac 的选中对话、置顶对话与独立窗口 frame 键改为 `ConversationRef.compositeKey`；新增 `ServerProfile` 与 `ServerProfileStore` 下沉到 `LuluBotClient`，Mac 远程服务器配置持久化在 `UserDefaults` 的 `LuluBotServerProfiles`，iOS 共享存储改存 `[ServerProfile]`；移除菜单栏 Helper 磁盘直读（语言与快捷键随 `MenuBarIPC.StatePayload` 同步）；`SnapshotCache.remove(for:)` 与 `RemoteFiles.clearCache(for:)` 在移除服务器时级联清理缓存。
- **彻底废弃 `rail-order` 与多服连接池**：服务端删除 `state/rail-order.json` 读写与 `arrangeRail`，Protocol v10 改为 `setConversationPinned { conversationId, pinned }`（仅更新对应 Bot / Group 的 `isPinned` 并广播 `bots` / `groups`），快照与事件移除 `railOrder`；Mac `AppState` 底层改用 `ServerConnectionPool<ConversationModels>` 连接本机与全部远程服务器，对话列表排序统一走共享的「置顶优先 + 最近更新时间倒序」，Mac 侧栏与 iOS 列表共用 `ServerConnectionPool.sortedConversations()`；`RemoteFiles` 去除全局单例，按连接经环境注入。

### 8.5 SQLite 单库存储（阶段 A，已完成）

- **目录与迁移**：`~/.lulubot/state/lulubot.db` 为唯一业务库（SQLite WAL，`-wal` / `-shm` 同目录），`state/schema.json` 为 `{"version":3,"storage":"sqlite"}`。一次性旧 JSON 迁移已从 Go 二进制移除，改由独立脚本 `scripts/oneoff/migrate_json_to_sqlite.py` 执行，不再自动导入：须先停止 server，确认 `state/schema.json` 为 `version=2` 且目标库不存在，脚本非阻塞获取 `run/server.sock.lock`、自动将整个数据目录备份到 `<home>.pre-sqlite-<时间戳>`（macOS `cp -c -R` APFS 克隆，Linux `cp -a`），再写 `state/lulubot.db.tmp`（内嵌清理后 v1 DDL、`user_version=1`、`next_task_seq` / `commit_seq=0` / `read_cursors_initialized`），校验实体计数（`source` 基于原始输入总行数，含坏 JSON 行）、原始看板行、`integrity_check=ok` 与 `foreign_key_check` 空；`--verify-bin <新构建 lulubot>` 为必填参数，在切换前调用 `lulubot store-check --db <tmp>` 先只读校验 `user_version > 0` 与必需表齐全，再做全表 Go 模型/SQLStore 解码核验，失败禁止 rename 与清理；通过后原子 rename 并改写 `schema.json`。任何会导致 Go 反序列化失败的坏字段（如坏 `completedAt`、坏定时任务时间）直接报错中止；孤儿/非法/坏历史行默认跳过并记入报告，`--strict` 时任一坏历史行、非法时间戳、孤儿、非法记录或冲突均非 0 退出且不 rename 不清理。若旧版看板 `board_state` 中仍有历史 `pendingWakeByThread` 等挂起唤醒标记，停服后、升级启动新 server 前可按需运行 `python3 scripts/oneoff/migrate_legacy_board_wakes.py --home "$LULUBOT_HOME" [--dry-run]`（幂等、仅操作 `lulubot.db`；入口非阻塞获取 `run/server.sock.lock`，server 运行中直接报错拒绝执行；支持 v2 与 v3 库：直接在 v2 库上把旧挂起标记转换为 queued 唤醒任务与看板事件并清空旧键，此时尚无 `board_deliveries` 表则不插入，启动新 server 后自动 v2→v3 并 flush queued 任务；v3 库则同步登记 `board_deliveries`；server 已不再自动迁移旧挂起标记）。**默认不推荐加 `--cleanup`**：先不带 `--cleanup` 迁移并启动新服验证，确认后再决定是否清理；显式 `--cleanup` 仅清理严格白名单内、本次迁移实际读取且核验无冲突/跳过/损坏、清理时无软链且 mtime/size 未变的精确托管直属路径（`state/` 7 个旧状态文件、`state/agent-sessions.json`、与 Bot/Thread 实体匹配的一级 `history.jsonl`、托管看板 `board-state.json`），不递归扫描同名文件；零字节/纯空白 JSON 标记损坏并禁止清理；`runDir` 子目录（如 `bots/*/work/history.jsonl`）、跳过/冲突/损坏来源、工作区同名文件（如 `projects/*/files/board-state.json`）及 `board.jsonl` 派生副本一律保留。server 启动时若检测到旧 JSON 会返回 `ErrLegacyDataNeedsMigration` 并提示脚本；已有库启动前做 `PRAGMA quick_check` 与 `user_version`（`0 < user_version <= 4`）校验并自动执行顺序迁移：v1→v2（工具组旧名 `magpieImage`/`magpieVideo` 迁为 `artifactImage`/`artifactVideo`，防止黑名单 fail-open）→v3（阶段 B 新增 `deliveries` 发件箱、`board_deliveries` 看板消费台账，以及 `tasks.retry_epoch` / `tasks.attempt_generation` 持久列）→v4（`artifactImage` / `artifactVideo` / `magpieImage` / `magpieVideo` 已合入 `artifacts`「生成制品」组，从各 Bot `disabledToolGroups` 中剥离并保序去重，保留 `artifacts` 与其他禁用项，避免新版协议解码 fail-closed 失败）；空库自动初始化到 v4，`user_version=0` 且已有表或高于 v4 直接拒绝启动。
- **连接与事务**：写池 `MaxOpenConns(1)` + `BEGIN IMMEDIATE` + `synchronous=FULL`（禁止降级 NORMAL），读池 `MaxOpenConns(4)` + `mode=ro`（附带 `mmap_size` 降低大字段加载逐页 pread 开销），PRAGMA 固定 `foreign_keys=ON`、`busy_timeout=5000`、`temp_store=MEMORY`、`journal_size_limit=67108864`。单任务更新 / 200 条活跃上限归档 / 卡片联动归档 / `DeleteBot` 在 `CommitTasks` 单事务完成，并返回 `CommitSeq` 供引擎镜像按序应用。关闭时先持 `txMu`，关闭读池后仅 server 模式启用 `EnableShutdownCheckpoint` 并执行 `PRAGMA wal_checkpoint(TRUNCATE)`（CLI 跳过以避免忙等），随后关闭写连接且不置空句柄，`Close` 幂等。**耐久性口径**：macOS 上 SQLite 的 `synchronous=FULL` 使用 `fsync` 而非 `F_FULLFSYNC`，仅保证进程崩溃安全，掉电可能丢失最近数笔提交；性能基准也在同一口径下测得。
- **读模型与派生副本**：历史分页使用 `(created_ms, seq)` 游标，搜索覆盖活跃任务、归档任务（`archived=1`）与 `topics/*.jsonl`；`board.jsonl` 仅作派生副本，由 server 单发布者从 `board_events` 串行原子替换（不 `fsync` 临时文件/目录），启动时仅在 `lulubot server` 的 `store.Open` 之后显式调用 `SyncAllBoards` 重建，CLI 不重建。
- **升级与回退**：升级前先停 server，运行 `python3 scripts/oneoff/migrate_json_to_sqlite.py --home "$LULUBOT_HOME" --verify-bin <新构建 lulubot>`（默认不加 `--cleanup`，验证新服正常后再决定是否清理旧源文件）；已有 v2 库的升级顺序为「停服 → 可选运行 `scripts/oneoff/migrate_legacy_board_wakes.py` 清理历史挂起唤醒标记 → 启动新 server 自动顺序迁移至 v4」（脚本也可在 v3 库上补跑，均持 `run/server.sock.lock` 互斥）；回退依赖迁移前自动生成的 `<home>.pre-sqlite-<时间戳>` 克隆备份与旧版二进制（不再提供导出命令）。`lulubot server` 启动顺序固定为：先拿单实例进程锁 `run/server.sock.lock`，再 `store.Open`，再 `SyncAllBoards`；停机先退出引擎与传输层，再 `Close` 存储，最后释放实例锁。
- **性能实测（macOS arm64，Apple M2 Pro，合成 950 条活跃任务约 4.3 MB 旧 `tasks.json`，一次性基准已随瘦身移除）**：`synchronous=FULL` 单任务更新提交 p50 ≈ 1.07 ms、p99 ≈ 1.36 ms（旧版整份 JSON 写 p50 ≈ 33.1 ms，约 31 倍加速；NORMAL 仅作对照 p50 ≈ 1.05 ms，生产 DSN 保持 FULL）；触发 200 条归档提交 p50 ≈ 0.79 ms、p99 ≈ 1.76 ms（阈值 ≤ 20 ms）；启动加载 `LoadTasksWithSeq` p50 ≈ 6.14 ms、p99 ≈ 6.97 ms，旧版整文件加载 p50 ≈ 13.82 ms、p99 ≈ 14.71 ms。上述数字与 macOS 持久化口径相同（`fsync`，非 `F_FULLFSYNC`，掉电可能丢最近数笔提交）。
- **macOS Helper 体积**：`Contents/Helpers/lulubot`（`CGO_ENABLED=0 go build -trimpath -ldflags "-s -w"`）由 `main@2ddd317` 的 28,320,002 字节（27.01 MiB）增至 32,501,938 字节（31.00 MiB），+4,181,936 字节（+3.99 MiB，+14.77%），来源为纯 Go SQLite 驱动与存储实现。
### 8.6 阶段 B 事务性发件箱与每话题串行 Worker（schema v3）

- **发件箱七类 kind**：`deliver` / `followup` / `reminder` / `schedule` / `interrupt` / `stop` / `keys`，与业务状态同一 `CommitTasks` 事务写入 `deliveries`（合法状态 `pending → sending → done | failed | indeterminate | superseded`）。每话题唯一 Worker 在 `runLoop` 内 `claimAndMarkSending` 合并领取与 `pending → sending` 落盘（单次投递提交增量 ≤ 1，同时在同事务立即写入 `tasks.attempt_generation` 封死 claim→ack 空窗），执行前复验 `retry_epoch`/代次/权限指纹/暂停版本等，控制操作按高优先级抢占并取消在途 attempt（含冷启动 needEnsure 阶段登记的 attempt ctx），`stop(force)` 失败保留屏障退避重试且不排在消息后。底层 herdr 对不明结果禁止盲目补发：消息类 IO 超时先按 `send_token` 查终端输出，已送达判 `done`，无法确认一律记 `indeterminate` 并映射为任务 `failed` 可一键重试，不直接判普通失败；启动对账在后台协程核对 `sending` 行，仅认 `send_token` 等可归因证据，不明转 `indeterminate`。启动时与周期维护循环会清理超过 7 天的终态 `deliveries` 与 `board_deliveries` 行（非终态与 7 天内终态保留）。
- **事务内回传与看板分批**：`reply` / 任务完成 / 失败 / 取消 / 子代理汇报在同一事务写入看板事件、`board_deliveries` 台账与 queued 回传/唤醒任务，失败整体回滚；唤醒按台账分批消费（每批 ≤10 条且 ≤4000 rune，首条超预算单独完整渲染，不截断单条，跳过的自提示事件也记已覆盖），ack 时只标实际渲染 seq 为 `delivered` 并把剩余绑定行转交下一批 queued 任务。精确按 `FromThreadID` 路由：目标关闭保持关闭不自动重开且不改投默认/其他话题，项目任务缺 `FromThreadID` 不落默认单聊；来源话题关闭、上游 Bot 删除、成员移除等永久不可达时 reply 正常结单 `completed` 并保存结论，看板回复事件照写、`board_deliveries` 标 `dropped`、写入可见系统记录并返回「结论已保存，但…未回传」提示，仅存储/事务瞬态失败才回滚；取消/归档不可达同样写可见系统记录且不阻塞取消。旧 `PendingWake*` 字段与代码已从 server 彻底移除，历史挂起标记按需由一次性脚本 `scripts/oneoff/migrate_legacy_board_wakes.py` 在停服后迁移（兼容 v2/v3，持 `run/server.sock.lock` 拒绝运行中 server；v2 库只写 queued 任务，启动新 server 后自动 v2→v3 并 flush）；仅剩 queued 任务启动自动 flush。
- **协作与子代理上限 20**：协作接力深度上限 `20`、Bot 间自动唤醒次数上限 `20`、子代理同一 `launch_id` 自动唤醒上限 `20`；子代理独立计数，不消耗 Bot 间预算，也不受项目 `CircuitBrokenByTurn` 误杀，超限仅触发单次限流告警。`subagent_send` 发送前同事务登记 `(launch_id, send_seq)` 并刷新 `ParentTaskID/ParentThreadID/TurnID`，拒绝覆盖未汇报旧轮次；登记后崩溃启动时按 `send_token` 确认未发则撤销、不明则显式告警并支持 `force=true` 人工解除。
- **状态机与重试防串单**：`tasks` 写入强制 5×5 状态迁移矩阵（同状态数据更新与历史 `running + Reply` 中间态放行；非法迁移返回 `ErrIllegalTransition` 包装 `ErrPreconditionFailed` 并回滚事务；历史异常数据原样可读）。`retryTask` 仅接受 `failed / cancelled`，校验话题开放与 Bot/话题归属，清空 `Reply/ErrorMessage/CompletedAt/AwaitTurnAfter/ReplyReminded/Steps`（保留 `PostReplies`）、生成新 `TurnID` 并持久化递增 `tasks.retry_epoch` 列；投递信封带 `<lulubot task="..." attempt="...">`，`tasks.attempt_generation` 列在 MarkDeliverySending 同事务即时更新，MCP `reply/post` 校验执行代次拒绝旧代迟到回调，旧 ack 不覆盖新轮次；旧终端未退出时先 `stop(force)` 隔离旧代。事务内存镜像使用轻量 Undo Log（回滚/panic 倒序恢复），store 事务实现内部 latch 首错并在 Commit 拒绝提交，校验统一为单一 `validateDeliveryLocked` 口径。`reply` 后迟到 `cancel` 幂等且不打断同话题下一单；历史 `running + Reply` 遇取消结单 `completed` 且副作用仅执行一次，先排 `interrupt` 再 flush 下一单；已 `cancelled` 任务再 `reply` 报「任务已停止」且不写 `Reply`。
- **性能实测（B3 基准 `TestB3PerformanceGates`，2000 条含多步 `Steps` 任务真实规模，非 race，本机 `synchronous=FULL`）**：单次投递提交增量 = 1（阈值 ≤1）；单次提交 p50 ≈ 1.60 ms（阈值 ≤2 ms），单次提交 alloc ≈ 1.69 MB（事务镜像已用 Undo Log 替代全量深拷贝）；看板/任务载荷构造 p99 ≈ 568 µs（阈值 ≤5 ms）。B3 全量门禁 `go test ./... -race -count=6` 通过（3066 passed），Linux `amd64/arm64` `CGO_ENABLED=0` 静态构建通过；`AGENTS.md` 与本文档已核对无过期 `PendingWake*` 符号。

---

## 9. 风险与未决问题

1. **阶段 0 工作量最大**：`AppState` 状态与 `@Observable` 视图绑定紧密，需要逐块迁移，期间保持每个提交可编译、可测试。
2. **Linux 上的 Foundation 差异**：`Process`、`FileManager`、`URLSession` 行为与 macOS 有细节差异，需要在 Linux CI 中跑核心测试而不只是编译。
3. **A2UI Swift core 的 Linux 兼容性**：依赖看起来只有 Foundation / JSONSchema / OrderedCollections，尚未实测。
4. **App 不在线时的通知**：⌘Q 后 App 仍常驻菜单栏，因此本阶段不受影响；若以后允许 App 完全退出，需要 server 侧的通知方案（macOS 上以 Helper App 身份发通知，或等移动端推送）。
5. **远程场景下的终端 attach**：「在终端 / Rex 中打开」只在 server 与客户端同机时可用；远程时需要 ssh + `hc attach`，留到第 3 阶段再定。
6. **AGENTS.md 需要同步改写的条款**：第 1 节模块表、第 3.1 节（herdr-core 与两级退出、`AppState` 启动契约）、第 3.2 节（任务机制的执行方从 App 改为 server）、第 4.1 节（钩子与注入路径）。每阶段落地时随代码一起更新。
