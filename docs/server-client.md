# LuluBot Server–Client 架构拆分设计

> 状态：草案（2026-12-04）。确认后按「分阶段计划」逐步落地，每阶段独立验收、可发版。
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
- 数据存储格式迁移（仍为 `~/.lulubot` 下的 JSON 文件）。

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

### 2.1 Target 划分

| Target | 平台 | 职责 |
| --- | --- | --- |
| `LuluBotKit` | macOS / iOS / Linux | 共享模型（`Bot` / `DispatchTask` / `BotSurface` / `BotSchedule` / `BotGroup` / `FeatureSettings` …）、协议消息定义、客户端 SDK（连接、请求、事件订阅、断线重连） |
| `LuluBotServer` | macOS / Linux | `BotEngine` 与全部编排逻辑、`BotStore`、`HerdrCoreRuntime`、`WorkspaceProvisioner`、IM（由 `LuluBotIM` 并入或作为其依赖）、传输层 |
| `lulubot-server` | macOS / Linux | 可执行入口：参数解析、监听、信号处理 |
| `lulubot` | macOS / Linux | CLI 客户端：`status`、`tasks`、`send`（SwiftPM 产物名 `lulubot-cli`，打包为 `Contents/Helpers/lulubot`，避开大小写不敏感文件系统上的 `LuluBot`） |
| `lulubot-mcp` | macOS / Linux | 注入 Agent 的 MCP Server，改为 server 的客户端 |
| `LuluBot`（App） | macOS | UI、草稿与上下文采集、快捷键、窗口、通知展示、Mac 能力提供者 |
| `LuluBotMenuBar` | macOS | 菜单栏 Helper（不变，状态改从 App 获取） |

现有 `LuluBotCore` 按「能否上 Linux」拆分：模型 → `LuluBotKit`；编排与运行时 → `LuluBotServer`；`CoreGraphics` / `ImageIO` 相关的界面辅助（`ImagePixelSize` / `TranscriptScrollEngine` / `ReplyScrollPolicy` / `FawnFacePainter` / `UserMessageCollapse`）→ 留在 Mac 侧（独立 target，供 App / MenuBar / 图标脚本共用）。

### 2.2 打包

- macOS：`lulubot-server` 与 `lulubot` 放进 App 包（`Contents/Helpers/`，与 `Herdr Core.app` 同级），用 `LuluBot Local Signing` 签名；App 负责拉起。
- Linux：`swift build --swift-sdk <arch>-swift-linux-musl` 产出静态单文件，自行部署（systemd user service 示例放 `docs/`，第 4 阶段再写）。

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
| `AppState+Group` | 群聊增删改、群消息投递、群会话停止 | server；侧栏顺序与置顶数据也归 server（跨端一致） |
| `AppState+Schedule` | 定时循环、到点触发、提醒去重、独立后台会话状态 | server |
| `AppState+IM` | 飞书渠道启停、收消息、回传回复 / 失败、卡片同步与回调 | server |
| `AppState` Bot / Agent / 设置的增删改 | `createBot` / `deleteBot` / `resetBotContext` / `switchBotAgent` / `updateFeatureSettings` … | server 提供方法 |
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

- **本机**：unix domain socket `~/.lulubot/server.sock`（权限 `0600`）。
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
3. 客户端 `state.snapshot` 拿全量（bots / agents / groups / railOrder / tasks 最近 N 条 / surfaces / schedules / statuses / activities / subagents / imStatuses / featureSettings），快照附带当前 `seq`。
4. `events.subscribe {since: seq}` 之后接收增量；server 保留最近一段事件环形缓冲，断线重连时 `since` 落在缓冲内则补发，否则返回 `resync_required`，客户端重新拉快照。

### 4.4 方法（首批，按领域分组）

| 领域 | 方法 |
| --- | --- |
| 连接 | `hello`、`state.snapshot`、`events.subscribe` |
| Bot / Agent | `bots.create` / `update` / `delete` / `resetContext` / `switchAgent` / `makeLead`，`agents.update` / `remove`，`skills.list` |
| 任务 | `tasks.dispatch`、`tasks.followUp`、`tasks.cancel`、`tasks.retry`、`tasks.history {botId, before, limit}` |
| 交互 | `bots.answerBlocked`、`bots.respondPermission`、`surfaces.submit`、`surfaces.dismiss` |
| 群聊 | `groups.create` / `rename` / `delete` / `removeMember`、`groups.dispatch`、`rail.arrange`、`rail.togglePin` |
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

- server 是 `~/.lulubot` 的唯一写者，内存状态为准、写盘为持久化；`BotStore` 的跨进程文件锁在迁移完成后只作为过渡保护。
- 第 1 阶段 `lulubot-mcp` 仍直接写 store，server 靠 `storeChanged` 广播感知；第 2 阶段起 MCP 工具在 server 内执行，写入后经 `BotStore.onChange` 刷新，广播已移除。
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
- **协议 v3**：消息仍是 Codable 枚举（未改成 JSON-RPC 方法名，iOS 客户端同样基于 `LuluBotKit`，没有必要）。`hello` 带 `Credential`（`token` 或 `pairing(code, deviceName)`），配对成功时应答 `issuedToken`；远程连接未握手成功前的任何请求都会被拒并断开，本机 unix socket 免凭据。
- **事件补发**：事件帧带 `seq`，server 以 `EventLog`（8 MB 字节预算的已编码帧）保留最近事件；`snapshot` 应答附 `EventCursor{epoch, seq}`，重连先发 `resume(cursor)`，补不上（server 重启或已丢弃）再拉快照。快照 / 补发与订阅在主线程同步完成，不漏不重。
- **文件**：`readFile(path, offset, length)` 分块读 server 上的文件；`uploadFile` 分块上传到 `~/.lulubot/uploads/<id>/`（server 启动清空），附件标为临时文件，投递时由 `BotStore` 拷进 inbox 并按 `contextKey` 改写内联标签路径。
- **鉴权存储**：`~/.lulubot/server/auth.json`（0600），配对码 8 位、10 分钟有效、一次性；`lulubot-server pair / tokens / revoke`。令牌只在握手时校验，吊销对已建立的连接要等它重连才生效。
- **Linux**：Core / IM / Kit / Server 去掉 CryptoKit（自带 MD5）、`OSAllocatedUnfairLock`、CoreGraphics / ImageIO、`proc_pidinfo`（改读 `/proc`）；A2UI 官方库依赖 Combine，只在 macOS 引入，Linux 上 `render_card` 只校验根组件；Markdown 富文本与链接识别仅供 App，Linux 上不编译。飞书长连接沿用 `URLSessionWebSocketTask`（FoundationNetworking），未换 NIO。
- **构建**：Static Linux SDK 必须配 swift.org 官方工具链（Xcode 自带编译器不兼容），产物完全静态链接（去符号后约 66 MB）；`scripts/linux/build.sh`，CI 见 `.github/workflows/linux.yml`，部署见 `docs/deploy-linux.md`。
- **App 远程模式**：见 AGENTS.md 3.1；远程会话的终端 attach 需 ssh 到服务器执行 `hc attach`（第 9 节第 5 条的结论）。

---

## 9. 风险与未决问题

1. **阶段 0 工作量最大**：`AppState` 状态与 `@Observable` 视图绑定紧密，需要逐块迁移，期间保持每个提交可编译、可测试。
2. **Linux 上的 Foundation 差异**：`Process`、`FileManager`、`URLSession` 行为与 macOS 有细节差异，需要在 Linux CI 中跑核心测试而不只是编译。
3. **A2UI Swift core 的 Linux 兼容性**：依赖看起来只有 Foundation / JSONSchema / OrderedCollections，尚未实测。
4. **App 不在线时的通知**：⌘Q 后 App 仍常驻菜单栏，因此本阶段不受影响；若以后允许 App 完全退出，需要 server 侧的通知方案（macOS 上以 Helper App 身份发通知，或等移动端推送）。
5. **远程场景下的终端 attach**：「在终端 / Rex 中打开」只在 server 与客户端同机时可用；远程时需要 ssh + `hc attach`，留到第 3 阶段再定。
6. **AGENTS.md 需要同步改写的条款**：第 1 节模块表、第 3.1 节（herdr-core 与两级退出、`AppState` 启动契约）、第 3.2 节（任务机制的执行方从 App 改为 server）、第 4.1 节（钩子与注入路径）。每阶段落地时随代码一起更新。
