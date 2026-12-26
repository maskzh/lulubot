# Lulu Bot Protocol v12 规范（语言中立线协议）

本文档定义 Protocol v12 相对 v11 的变化。v12 在服务端完整引入 **Thread（话题）** 模型，支持单 Bot 多话题并行，并彻底移除已弃用的群聊协议面、运行态与数据模型；传输层、帧结构、时间戳、二进制编码与通用前向兼容规则沿用 v11。

---

## 1. 握手与版本校验

- 当前协议版本号：`12`（`protocol.Version = 12`）。
- `hello` 请求须携带 `protocolVersion: 12`。
- 版本不一致时服务端返回 `error.code = "protocol_mismatch"`，文案包含升级提示：
  - 客户端版本低于服务端：`协议版本不一致：server 12，客户端 <n>，请升级客户端`
  - 客户端版本高于服务端：`协议版本不一致：server 12，客户端 <n>，请升级服务端`
- 远程连接在版本不匹配后立即断开，不进入降级模式。

---

## 2. 核心模型变更

### 2.1 `Bot`

`Bot` 移除会话运行字段，会话状态全部迁移到 `Thread`：

- 移除：`herdrSessionName`、`sessionId`、`hasConversation`。
- 保留：`id`, `name`, `agentId`, `workspacePath`, `memoryNamespace`, `enabledMCPs`, `enabledSkills`, `createdAt`, `summary?`, `avatar?`, `isLead`, `isPinned?`, `hotKey?`, `imChannels`, `disabledToolGroups`, `scheduleAgentId?`, `model?`, `effort?`。

### 2.2 `Thread`（`state/threads.json`）

| 字段 | 类型 | 说明 |
| --- | --- | --- |
| `id` | `string` | 话题 ID；每个 Bot 的默认话题 ID 等于 `bot.id` |
| `botId` | `string` | 所属 Bot |
| `title` | `string` | 话题标题 |
| `kind` | `"default" \| "user" \| "dispatch" \| "schedule"` | 默认 / 用户新建 / Bot 派单 / 独立定时任务 |
| `status` | `"open" \| "closed"` | 关闭后立即回收终端 |
| `runDir` | `string` | 托管运行目录；默认话题为 Bot 的 `workspacePath`，其他话题为 `~/.lulubot/threads/<threadId>/` |
| `targetDir?` | `string` | 可选外部目标目录 |
| `launchMode` | `"hosted" \| "direct"` | 托管目录启动 / 在目标目录直接启动（仅 Claude Code 支持 direct） |
| `agentId` | `string` | 话题固化的外部 Agent ID |
| `session` | `ThreadSession` | 外部引擎会话绑定 |
| `generation` | `int` | 单调递增的执行代次 |
| `run?` | `ThreadRun` | 当前执行意图；无存活执行时省略 |
| `scheduleId?` | `string` | `kind = "schedule"` 时关联的定时任务 ID |
| `createdAt`, `updatedAt`, `lastActiveAt` | `Timestamp` | 时间字段 |

`ThreadSession`：
```json
{"integration": "claudeCode|codex|agy|pi", "externalId": "...", "state": "none|pending|bound"}
```
- Claude Code / Pi 新建话题时预分配 UUID 并直接为 `bound`。
- Codex / AGY 首次启动为 `pending`，待 Hook 回写真实会话 ID 后转为 `bound`。

`ThreadRun`：
```json
{"generation": 3, "terminalName": "th-1a2b3c4d5e6f7a8b-g3", "state": "starting|running|stopping", "startedAt": "<RFC3339>"}
```
- `run` 是执行意图的唯一持久真源；`state = "stopping"` 即表示正在停止，不另设内存守卫。
- 仅开放且 `run` 为空的话题允许递增 `generation` 启动新一代；`stopping` 必须确认终端退出并清空 `run` 后才能重启。

### 2.3 话题终端名与绑定反查

- 终端名格式：`th-<sha256(threadId) 前 16 位十六进制>-g<generation>`，长度恒 ≤ 32 字符，满足 herdr 上限；生成前检查现有话题短键无冲突。
- Hook、MCP 等携带的 `sessionKey` 即当前代次终端名。
- 服务端只认持久化绑定表的精确匹配：`BotID`、当前开放话题的 `Thread.Run.terminalName` 与 `generation` 全部一致才视为有效调用方；不再按短键解析兜底。
- 旧代次、跨 Bot、已关闭话题或名称不匹配的 Hook、`reply`、`render`、卡片回调一律丢弃，且在落盘、通知等待者、修改已读游标之前完成校验，未通过不改任何状态。
- 启动/重连对账直接停掉带 `th-` 前缀但不属于任何当前 `Run.terminalName` 的存活终端。

### 2.4 已移除的群聊模型

- 移除请求方法：`createGroup`、`deleteGroup`、`renameGroup`、`removeMember`、`postGroupMessage`。
- 移除模型、事件与字段：`BotGroup`、`groups` 事件、`DispatchTask.groupId`、`SearchConversationGroup.isGroup`、`botStatuses`、`botActivities`、`subagentsByBot`、`scheduleSessionStatuses`。
- 磁盘上的历史群聊数据（如 `groups.json`）保留，不再进入线上协议；迁移时旧群聊任务不再进入任何默认话题。

---

## 3. 请求方法与按 `threadId` 寻址

### 3.1 新增话题管理方法

| `method` | `params` | 成功 `result` |
| --- | --- | --- |
| `createThread` | `botId: string`, `title?: string`, `targetDir?: string` | `{"thread": Thread}`（首次应答类型 `thread`） |
| `closeThread` | `threadId: string` | `{"thread": Thread}`；先写盘关闭成功再广播 `threads` 事件 `removedIds`、取消未完成任务并回收终端；写盘失败返回错误且保持原状态 |
| `renameThread` | `threadId: string`, `title: string` | `{"thread": Thread}` |

默认话题（`kind = "default"`）不可关闭。

### 3.2 参数由 `bot` / `conversationId` 改为 `threadId`

| `method` | v12 `params` 关键变化 |
| --- | --- |
| `taskHistory` | `threadId: string`, `beforeTaskId?: string`, `limit: int` |
| `searchMessages` | `query`, `threadId?: string`, `limit?` |
| `markRead` | `threadId: string`, `at: "<RFC3339>"` |
| `markUnread` | `threadId: string` |
| `setConversationPinned` | `threadId: string`, `pinned: bool`（置顶状态仍落盘在 Bot 上，协议按话题寻址） |
| `dispatchUserMessage` | `threadId: string`（原 `bot` 字段改为 `threadId`）, `prompt`, `displayPrompt`, `segments?`, `attachments?`, `sendNow?` |
| `stopConversation` | `threadId: string` |
| `answerBlocked` | `threadId: string`, `text: string` |
| `respondToPermission` | `threadId: string`, `allow: bool` |
| `submitSurfaceAction` | `surface: BotSurface`（携带 `threadId`、`generation`）, `actionName`, `context?`, `data?` |
| `dismissSurface` | `surface: BotSurface` |

### 3.3 应答与事件载荷

- 新增应答分支：`{"thread": Thread}`（`createThread` / `closeThread` / `renameThread`）。
- `taskHistory`、`searchMessages` 结果沿用 v11 结构，但按话题分页/过滤，搜索结果按命中话题聚合；`conversationId` 统一为 `threadId`。
- `DispatchTask` 新增 `threadId: string`、`fromThreadId?: string`，移除 `groupId?`；`ConversationID()` 返回 `threadId`（缺失时回退 `botId`）。
- `BotSurface` 新增 `threadId?: string`、`generation?: int`；卡片回调先校验所属话题归属、开放状态与 `generation`，通过后才写入动作、通知等待者、改已读并投递回调。
- `BotSchedule` 新增 `threadId?: string`：主会话模式指向默认话题，独立会话模式指向 `thread-<scheduleId>` 话题。
- `EngineSnapshot` 以 `threads: [Thread]`（仅包含开放话题，按 Bot、默认话题优先、最近活跃排序）、`threadStatuses`、`threadActivities`、`subagentsByThread` 替代旧 Bot 维度字段；`sessionTitles`、`readCursors`、`botModels`、`botUsages` 等按话题 ID 索引的字典使用 `threadId` 作为键。

---

## 4. 事件变更

| `event` | `data` 字段 | 说明 |
| --- | --- | --- |
| `threads` | `upserted: [Thread]`, `removedIds: [string]` | 话题新增/更新与关闭移除的增量事件 |
| `threadStatuses` | `threadStatuses: {threadId: BotRuntimeStatus}` | 各话题运行态全量字典替换 |
| `threadActivities` | `threadActivities: {threadId: BotActivity}` | 各话题实时过程活动全量字典替换 |
| `subagents` | `subagentsByThread: {threadId: [SubagentTerminalInfo]}` | 各父话题下子代理终端列表替换 |

以下事件被移除：`groups`、`botStatuses`、`botActivities`、`scheduleSessionStatuses`。其余事件（`bots`、`agents`、`tasks`、`tasksChanged`、`taskSteps`、`surfaces`、`schedules`、`readCursors`、`sessionTitles`、`notify`、`clearNotifications`、`toast`、`generatedContents` 等）结构保持兼容，其中与话题相关的字典键均为 `threadId`。

---

## 5. Hook、MCP 与工具语义

### 5.1 `sessionKey` 解析

- `hook`、`statusLine`、`mcpSession`、`mcpCall` 的 `sessionKey` 为话题终端名。
- `hook` / `statusLine` 的空 `sessionKey` 直接丢弃，不再回退默认话题；无法解析、Bot 不匹配、已是旧代次、话题已关闭或终端不匹配时静默丢弃，不修改会话绑定、活动或用量。
- `mcpCall` 显式 `sessionKey` 必须精确匹配当前开放话题的 `Run`；空 `sessionKey` 仅用于本机 CLI 用户命令，回退到该 Bot 默认话题。
- MCP 写工具在落盘前统一复核调用方话题仍开放、代次与终端匹配；旧代次或跨 Bot 返回 `当前话题会话已失效或已被新代次替换，已丢弃本次调用`。
- Hook 回写的会话 ID 写入该话题的 `Thread.Session`（而非 Bot）。

### 5.2 MCP 工具

- `bot_message_send` 新增可选参数 `thread?: "new" | "<threadId>"`：
  - `"new"` 或不传：新建 `kind = "dispatch"` 话题（继承发起话题的 `targetDir`）；
  - 已有 `<threadId>`：投递到该话题；先解析发起话题及本轮父任务，再按 `FromThreadID` + 父任务判定能否合并：同一发起话题、同一父回合且目标任务运行中时作为追问并入，排队中任务合并 Prompt；不同回合不误合并；
  - 支持发给 Bot 自己；返回 JSON 字符串 `{"taskId": string, "threadId": string}`；
  - 派单结果默认回传到发起话题（`fromThreadId`），无发起话题时回默认话题。
- 新增 `bot_message_cancel`：`{ "task_id": string, "reason"?: string }`。在主循环内按任务记录校验只有派单发起话题可以取消；排队与运行取消共用统一结束与回流入口，保留 `reason` 写入协作板系统条目并按发起话题（`FromThreadID`，含同 Bot 不同话题的自派）回传；运行取消先完成终端中断再放行下一任务。
- `reply`、`post`、`render`、`schedule_create` 等工具按调用方话题生效；`schedule_create` 新建独立会话时创建 `kind = "schedule"` 话题。

---

## 6. 执行、并发与目录约束

- 同一话题严格串行：已有运行中任务时，新消息进入追问或排队；不同话题并行执行，取消/中断只作用于目标话题。
- 同 Bot 多个话题指向同一 `targetDir` 时均可运行，后启动话题的首条消息前附 worktree 建议提示（不强制阻断）。
- 所有引擎（`claudeCode` / `codex` / `agy` / `pi`）在话题运行前后均不向 `targetDir` 写入任何文件：
  - hosted 模式在 `runDir` 生成指令/引擎配置，并以 `runDir/target` 软链指向 `targetDir`，通过授权参数 `--add-dir` 等方式访问目标目录；
  - Claude Code direct 模式在 `targetDir` 以 cwd 运行，配置、指令文件与会话仍写入 `runDir`，通过命令行参数注入；
  - 未绑定会话的 Codex / AGY 冷启动时注入本话题最近问答原文，启动命令不含 `--last` / `--continue`。
- 执行意图先持久化：仅开放且 `Run == nil` 的话题可写 `starting`；终端启动成功后再按代次 CAS 推进为 `running`，推进失败立即停掉刚启动的终端。停止统一走幂等流程：按代次 CAS 写 `stopping` → 停终端 → 按代次 CAS 清空 `Run`，失败保留 `stopping` 供对账/回收重试。
- 每个话题一把串行锁，覆盖「启动 + 首条投递」、停止与对账；对账区分终端存活、已结束与查询失败，不会清掉正在 `starting` 的 `Run`，并处理已关闭但仍有 `Run` 的残留、回收旧代次 `th-` 存活终端；未知归属终端保留并报告。
- 仅确认外部会话恢复失败（终端查询成功且已离线）才清空绑定走冷启动；持久化或终端状态查询失败直接返回错误，不吞成 fresh。
- 空闲回收推广到话题：`closed` 话题立即回收终端；空闲话题回收终端并保留会话绑定，等待下次投递恢复；定时任务到达前不会被回收。
- 协作板已读/待唤醒水位与子代理归属按 `threadId` 维度记录；唤醒预算熔断沿用全局上限。

---

## 7. 存储与一次性迁移

- `state/threads.json`：全部话题元数据，原子替换写入。
- `state/schema.json`：`{"version": 2}` 标记 v12 数据布局；版本低于 2 时启动自动执行一次迁移，完成后重复执行幂等。
- 迁移前将整个 `state/` 备份到 `state.bak-<UTC 时间戳>/`（同名冲突自动追加序号）。
- v2 之后 `state/threads.json` 缺失或损坏时读取报错，中止所有写入与清理，不回退空数组覆盖。
- 迁移规则：
  - 每个存量 Bot 生成默认话题：`id = bot.id`、`kind = "default"`、`runDir = bot.workspacePath`、`session.integration = 对应 Agent 的真实 integration`（查不到留空，不填 `agentId`）。
  - 只有 Claude Code / Pi 可在无 Hook 记录时预分配本地会话 ID；Codex / AGY 无真实 Hook 记录置 `session.state = "none"`，走冷启动补本话题问答；旧终端运行态单独按旧终端名保留参与启动对账。
  - 存量单聊任务补齐 `threadId = botId`，任一行解码失败直接返回错误并保留原件；旧群聊任务（存在 `groupId`）丢弃；旧卡片补齐 `threadId = botId`。
  - 主会话定时任务 `threadId = botId`；独立会话定时任务创建 `kind = "schedule"` 话题，`id = thread-<scheduleId>`，已知旧终端名保留在 `run` 中参与启动对账，有 Hook 记录时才写会话绑定。
  - `read-cursors.json`、`history.jsonl` 等以 Bot ID 为键的历史/未读数据因默认话题沿用 `botId` 而直接归属默认话题；`Bot.isPinned` 等 Bot 配置保持不变。
- 启动清理不再按「未出现在索引中」反向差集删除历史文件、任务或已读游标，保留已关闭话题历史；删除操作仅作用于 `bots/` 或 `threads/` 下托管的实体目录，严禁穿越软链。
- `PruneOrphanedState` 同时识别旧终端命名与新 `th-` 命名空间，保留仍有归属的终端记录。

---

## 8. 错误码

沿用 v11：`protocol_mismatch`、`unauthenticated`、`unauthorized`、`cursor_expired`、`invalid_params`、`not_found`、`not_implemented`、`unknown_method`、`failed`。已移除的群聊方法按 `unknown_method` 处理。
