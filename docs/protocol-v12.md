# Lulu Bot Protocol v12 规范（语言中立线协议）

本文档定义 Protocol v12 相对 v11 的变化。v12 在服务端完整引入 **Thread（话题）** 模型，支持单 Bot 多话题并行，并彻底移除已弃用的群聊协议面、运行态与数据模型；传输层、帧结构、时间戳、二进制编码与通用前向兼容规则沿用 v11。

> **2026-12-27 修订**：依据 `docs/adr-thread-as-work-item.md`，项目看板卡片（`BoardCard` / `ProjectBoardSummary` / `board_post.card`）已停用，并在 v13 中移除；新增的 `Thread.dispatchedByBotId`、`reopenThread`、`listClosedThreads`、`reply.close` 在 v12 上以纯加法先行引入，详见 `docs/protocol-v13.md`。下文标注「v13 移除」的段落只用于理解历史实现。

> 术语更新（2026-12-27）：界面「话题」已改称「会话」，「默认话题」改称「主会话」，见 [adr-session-terminology.md](adr-session-terminology.md)；本文正文保留原词。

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
- 新增 `projectId?`：为空表示长期角色；有值表示项目角色。项目角色随项目归档停服（禁止投递、撤销 MCP 权限），但保留 Bot 记录用于历史署名与只读展示（由所属 `Project.status` 单一真源推导，不在 Bot 上冗余 `archived` 字段）。

### 2.2 `Thread`（`state/threads.json`）

| 字段 | 类型 | 说明 |
| --- | --- | --- |
| `id` | `string` | 话题 ID；每个 Bot 的默认话题 ID 等于 `bot.id` |
| `botId` | `string` | 所属 Bot |
| `projectId?` | `string` | 话题所属项目 ID；为空表示不属于任何项目；项目角色的话题自动归属其项目 |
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
| `createThread` | `botId: string`, `title?: string`, `targetDir?: string`, `projectId?: string` | `{"thread": Thread}`（首次应答类型 `thread`）；`projectId` 仅可为活跃项目且该 Bot 必须是项目成员（项目角色自动绑定所属项目）；不再使用变参 |
| `closeThread` | `threadId: string` | `{"thread": Thread}`；先写盘关闭成功再广播 `threads` 事件 `removedIds`、取消未完成任务并回收终端；写盘失败返回错误且保持原状态 |
| `renameThread` | `threadId: string`, `title: string` | `{"thread": Thread}` |

默认话题（`kind = "default"`）不可关闭。

### 3.2 参数由 `bot` / `conversationId` 改为 `threadId`

| `method` | v12 `params` 关键变化 |
| --- | --- |
| `taskHistory` | `threadId: string`, `beforeTaskId?: string`, `limit: int` |
| `searchMessages` | `query`, `threadId?: string`, `limit?`, `projectsOnly?: bool`（默认只搜单聊与群聊，`true` 只搜项目会话与项目角色主会话；系统后台会话始终排除） |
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
- `DispatchTask` 新增 `threadId: string`、`fromThreadId?: string`、`turnId?: string`（用户一次发言生成的回合 ID，派单与自动唤醒继承，用于项目唤醒预算统计），移除 `groupId?`；`ConversationID()` 返回 `threadId`（缺失时回退 `botId`）。
- `BotSurface` 新增 `threadId?: string`、`generation?: int`；卡片回调先校验所属话题归属、开放状态与 `generation`，通过后才写入动作、通知等待者、改已读并投递回调。
- `BotSchedule` 新增 `threadId?: string`：主会话模式指向默认话题，独立会话模式指向 `thread-<scheduleId>` 话题。
- `EngineSnapshot` 以 `threads: [Thread]`（仅包含开放话题，按 Bot、默认话题优先、最近活跃排序）、`threadStatuses`、`threadActivities`、`subagentsByThread` 替代旧 Bot 维度字段；`sessionTitles`、`readCursors`、`botModels`、`botUsages` 等按话题 ID 索引的字典使用 `threadId` 作为键。
- `EngineSnapshot` 新增 `projects: [Project]` 与 `projectBoards: {projectId: ProjectBoardSummary}`（轻量看板派生摘要：仅卡片列表，话题运行态复用 `threadStatuses`，不下发 `board.jsonl` 条目流）。**`projectBoards` 已冻结（ADR Step 1 起不再产生新卡片），v13 移除。**
- 新增应答分支（ADR Step 1 先行引入）：`reopenThread` → `{"thread": Thread}`；`listClosedThreads` → `{"closedThreads": [Thread], "nextCursor"?: string}`。`Thread` 新增可选字段 `dispatchedByBotId?`。见 `docs/protocol-v13.md` §2–§3。

---

## 4. 事件变更

| `event` | `data` 字段 | 说明 |
| --- | --- | --- |
| `threads` | `upserted: [Thread]`, `removedIds: [string]` | 话题新增/更新与关闭移除的增量事件 |
| `threadStatuses` | `threadStatuses: {threadId: BotRuntimeStatus}` | 各话题运行态全量字典替换 |
| `threadActivities` | `threadActivities: {threadId: BotActivity}` | 各话题实时过程活动全量字典替换 |
| `subagents` | `subagentsByThread: {threadId: [SubagentTerminalInfo]}` | 各父话题下子代理终端列表替换 |
| `projects` | `projects: [Project]`, `projectBoards: {projectId: ProjectBoardSummary}` | 项目全量列表与看板摘要替换；仅在 `kind=card` 或项目元数据变化时广播，不随 read/wake/reply 广播（v13 起只剩 `projects`） |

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
- Lead 专属项目工具（core 工具组）：`project_list` / `project_create` / `project_update` / `project_invite_member` / `project_remove_member` / `project_archive`；普通非 Lead Bot 不暴露且后端拒绝，项目 Lead 仅能操作自己担任 Lead 的项目且不能 `project_create`，详见 §9.5。

---

## 6. 执行、并发与目录约束

- 同一话题严格串行：已有运行中任务时，新消息进入追问或排队；不同话题并行执行，取消/中断只作用于目标话题。
- 同 Bot 多个话题指向同一 `targetDir` 时均可运行，后启动话题的首条消息前附 worktree 建议提示（不强制阻断）。
- 所有引擎（`claudeCode` / `codex` / `agy` / `pi`）在话题运行前后均不向 `targetDir` 写入任何文件：
  - hosted 模式在 `runDir` 生成指令/引擎配置，并以 `runDir/target` 软链指向 `targetDir`，通过引擎授权参数访问目标目录（Claude Code 写入 `RunDir/.claude/settings.local.json` 的 `permissions.additionalDirectories` / `permissions.allow`，不使用会触发交互确认的 `--add-dir`）；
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

---

## 9. P2：项目、项目 Bot、共享看板（协议 v12 增补）

Protocol 版本保持 `12`，以下为 P2-Step 1 在 v12 上补充的项目协作协议面。

### 9.1 数据模型

`Project`（持久化在 `state/projects.json`，原子替换写）：

| 字段 | 类型 | 说明 |
| --- | --- | --- |
| `id` | `string` | 项目 ID（`prj-...`） |
| `name` | `string` | 项目名称 |
| `dir?` | `string` | 外部项目目录引用（真实路径）；为空时项目文档位于 `~/.lulubot/projects/<id>/docs/`。服务端绝不向 `dir` 写入、删除或改名任何文件 |
| `leadBotId` | `string` | 项目 lead（项目创建时必填，默认全局 Lead，可为长期角色或项目角色） |
| `memberBotIds` | `string[]` | 仅存受邀的长期角色；项目角色按 `Bot.projectId` 反查，不重复维护 |
| `status` | `"active" \| "archiving" \| "archived"` | 活跃 / 归档中（禁新派单与延迟唤醒）/ 已归档（停服、看板冻结） |
| `createdAt` / `archivedAt?` | `Timestamp` | 时间字段 |

项目目录布局：
```text
~/.lulubot/projects/<project-id>/
├─ board.jsonl       # 唯一写日志（append-only，唯一真源）
├─ board-state.json  # 可丢弃缓存：卡片视图 + lastSeq + 已读水位 + 按 (boardKey, turnId) 唤醒预算计数与旧协作板元数据
├─ docs/             # 无外部 dir 时放 AGENTS.md / CONTEXT.md
└─ files/            # 多 Bot 共享产物与大文件（硬红线：服务端绝不写入任何状态或进度文件）
```
- 不再创建隐式项目记录；非项目协作继续使用 `bots/shared/<rootTaskId>/`，与项目看板共用同一 `store.BoardEntry` / `BoardState` 引擎，仅看板键不同（项目看板用 `prj-` 前缀项目 ID，非项目看板用根任务 ID）。
- `state/projects.json` 严格读取：文件缺失视为首次空库；空文件、非数组或坏 JSON 报错并保留原件，`UpsertProject` / `SaveProjects` 拒绝覆盖损坏索引。

### 9.2 看板日志与投影

> 卡片部分（`card` 字段、写前校验、`ProjectBoardSummary`）已停用，v13 移除。新写入不再接受 `kind=card`，历史条目只读兼容、不再投影，见 `docs/protocol-v13.md` §6。

`board.jsonl` 每行一条统一 `store.BoardEntry`（项目看板与非项目协作共用）：

```json
{
  "seq": 42,
  "ts": "<RFC3339>",
  "kind": "root|dispatch|reply|note|card|feedback|subagent|read|wake|system",
  "turnId": "u-20261226-093000-ab12",
  "taskId": "...",
  "parentTaskId": "...",
  "fromBotId": "...", "fromName": "...", "fromThreadId": "...",
  "targetBotId": "...", "targetName": "...", "targetThreadId": "...",
  "mentions": ["..."],
  "text": "...",
  "card": {
    "id": "c-7", "rev": 3, "title": "...",
    "status": "todo|doing|blocked|done",
    "ownerBotId": "...", "threadId": "...", "result": "...", "artifacts": ["/abs/path"]
  },
  "depth": 1,
  "readSeq": 42,
  "dedupKey": "..."
}
```

- 首次访问看板时在 store 锁内按 `board.jsonl` 顺序重放构建内存投影，后续追加成功即推进内存 `lastSeq`；`board-state.json` 删除或落后于日志均可丢弃重建，冷启动不盲信旧投影，因此不会重复 `seq` 或重置预算。读取出错或中间行损坏直接报错并中止追加（不改写损坏文件），仅容忍并截断末尾无换行的崩溃半行。
- 只有 `kind = "card"` 改变卡片投影；重放可精确恢复卡片、`lastSeq`、`readSeqByThread`、`wakeCountByTurn`、`circuitBrokenByTurn` 与去重索引（`kind=read` 记录已读水位，`kind=wake` 记录实际自动唤醒扣次，`dedupKey` 幂等去重）。
- 写前校验规则：
  1. 新卡 `rev = 1`，仅项目 lead 或用户可创建；
  2. 更新必须 `rev = 当前 rev + 1` 且写者为当前 `ownerBotId` / lead / 用户；版本冲突拒绝并以 `note` 保留历史；
  3. 旧负责人迟到的更新被拒绝并降级为 `note` 保留历史；
  4. 改派 `ownerBotId` / `threadId` 仅 lead 或用户可执行；
  5. 负责人必须是项目成员；`threadId` 绑定必须同时满足属于本项目、属于当前负责人、为开放话题；改派未指定 `thread` 时清空旧绑定。
- 客户端只接收 `ProjectBoardSummary`（`projectId`、`cards[]`），不推送 `board.jsonl` 条目流；运行态由已有 `threadStatuses` 事件提供。

### 9.3 星型拓扑与唤醒预算

- 项目内派单（`bot_message_send`）仅允许：用户 → 任意成员、lead → 任意成员、成员 → lead；成员之间直接派单被拒绝并提示「请经 lead」。正文中的 `@名字` 只是文本，不触发唤醒。
- 自动唤醒预算按 `(boardKey, turnId)` 统计：接力深度 ≤ 4、自动唤醒次数 ≤ 12；所有自动唤醒（含异步 subagent 汇报）都扣次。用户每次发言生成新的 `turnId`（`u-YYYYMMDD-HHMMSS-xxxx`），自动重置预算；非项目协作看板沿用按根任务的总次数与深度保护。
- 超限即熔断：停止自动唤醒，写入 `kind = "system"` 熔断条目（`dedupKey = "circuit-break:<turnId>"`），通知 lead 一次，并为用户创建一张 `mode = "blocking"` 的可接管阻塞卡片。
- 单一自动投递与去重：创建话题/任务前先校验该回合熔断与接力深度；按稳定来源事件去重后再计预算（子代理按 `LaunchID` + 汇报轮次区分同父任务的不同子代理）；`wake` 条目携带可复用 `taskId`，任务落盘失败重试不重复扣预算。
- 非项目协作：沿用按根任务看板（`bots/shared/<rootTaskId>/`），不创建隐式项目、不镜像双写；显式项目与它共用同一看板引擎、唤醒、注入（含 `pending`）、熔断与完成路由。

### 9.4 项目管理 RPC（客户端 UI 与 `lulubot project` CLI）

以下方法成功应答统一为 `ProjectResult` 类型（特征键 `project`）：
```json
{"project": Project, "blockers": ["..."], "needsConfirm": false, "archived": false}
```

| `method` | `params` | 说明 |
| --- | --- | --- |
| `createProject` | `name: string`, `dir?: string`, `leadBotId?: string`, `newLead?: { name: string, agentId?: string, templateBotId?: string }` | 新建项目；`leadBotId` 缺省取全局 Lead；`dir` 校验真实路径仅作引用。`newLead` 同步新建项目角色（`Bot.projectId` = 新项目）并直接担任 Lead，与 `leadBotId` 互斥（同传返回 `InvalidParams`）；`agentId` 与 `templateBotId` 至少其一，语义同 MCP `bot_create`（显式 `agentId` 优先，模板复制人设与 Agent / Model / Effort，不复制记忆、历史、IM、凭据与 Lead 权限）；Bot、项目与默认会话同一事务落盘，任一步失败不留残余 |
| `updateProject` | `projectId: string`, `name?: string`, `dir?: string`, `clearDir?: bool`, `leadBotId?: string` | 更新项目元数据（仅保留 `projectId`，无 `id` 别名） |
| `inviteProjectMember` | `projectId: string`, `botId: string` | 邀请长期角色加入 `memberBotIds`（项目角色不可受邀） |
| `removeProjectMember` | `projectId: string`, `botId: string` | 移除受邀成员（不可移除 lead） |
| `archiveProject` | `projectId: string`, `confirm?: bool` | `confirm=false` 仅返回阻塞项与 `needsConfirm=true`；`confirm=true` 执行安全归档并返回 `archived=true`；已归档幂等返回且不改 `archivedAt` |

归档安全边界：置 `archiving` 拒新派单/延迟唤醒 → 汇总阻塞项（项目内运行中/阻塞话题；ADR Step 1 起不再统计卡片）→ 对全部 `Thread.projectId == 本项目` 话题取消存量任务并复用 `stopThreadRun` 停终端，**不关闭话题**（不再调 `closeThreadLocked`）；归档后所有成员话题保留开放只读可查，写入与新建由 `Project.Status` 经唯一 `threadServiceErrLocked` 冻结，空闲回收也不会关闭非活跃项目的只读话题 → 仅清理项目角色非默认话题 `RunDir` 中可再生的托管配置/软链 → 冻结看板置 `archived`；启动对账续做 `archiving`。**绝不**递归删除 `RunDir`（保留 `history.jsonl`）、绝不删除或修改外部 `dir`/worktree、绝不停长期角色在其他项目或私聊中的话题、绝不删除或改写看板日志与对话记录。`createProject`/`updateProject` 拒绝 `dir` 落入 LuluBot 托管数据目录。

### 9.5 MCP 工具与运行环境

- `bot_create` 参数 `name`, `summary?`, `persona?`（等价 instructions）, `agent?`, `instructions?`, `project?`, `template_bot?`：
  - 带 `project` 时创建项目角色，仅该项目 lead 可调用；`template_bot` 只复制人设与默认引擎配置快照（Agent / Model / Effort），不复制记忆、历史、IM、凭据与 Lead 权限。
- 原生项目工具（归属 core 工具组，复用引擎项目逻辑）：
  - `project_list`：`{}`，全局 Lead 看全部项目；仅项目 Lead 只看自己任 Lead 的项目。返回项目 ID、名称、状态、Lead、成员、绑定目录，以及开放话题 / 工作中 / 等确认计数（ADR Step 1 起替代看板卡片统计）。
  - `project_create`：`{name, dir?, lead?}`，仅全局 Lead 可注册与调用（后端二次校验 `IsLead`）；`lead` 为 Bot 名称或 ID，默认调用方自己。
  - `project_update`：`{project, name?, dir?, clear_dir?, lead?}`，全局 Lead 或该项目 Lead 可调用。
  - `project_invite_member`：`{project, bot}`，邀请长期 Bot 加入项目；全局 Lead 或该项目 Lead 可调用。
  - `project_remove_member`：`{project, bot}`，移除受邀成员；全局 Lead 或该项目 Lead 可调用。
  - `project_archive`：`{project, confirm?}`，`confirm` 严格为 JSON 布尔值（缺省 false，其他类型报参数错误）；默认只返回预检结果、项目 ID 与阻塞项并提示先征得用户确认，`confirm=true` 才执行归档；全局 Lead 或该项目 Lead 可调用。
  - 解析与权限：`project` 完整 ID 优先，名称重名时报歧义并要求改用完整 ID；权限与状态在写入闭包内按最新项目复核。普通非 Lead Bot 不暴露且后端拒绝全部 6 个工具；仅活跃项目 Lead 具备项目 Lead 权限，只能操作自己担任 Lead 的项目，不能创建新项目。
- `board_post`：`{text}`，项目共享看板唯一写工具，只写 `note`（`card` 参数已移除，见 ADR §5.5）。
- `board_snapshot`：`{}`，项目看板唯一读工具，输出从 Thread 派生的「开放话题 + 未读」（格式见 ADR §5.5）：Lead 得本项目全部开放话题（用户话题只有标题与状态），成员只得自己的开放话题；未读裁剪不变，并推进调用话题的已读水位。
- `reply` 新增 `close?: boolean`：只对「Bot 派单任务 + 本人的开放派单话题 + 活跃项目 + 无其他未完成任务」生效，见 ADR §5.2。
- 项目层指令：话题/Bot 工作区 `AGENTS.md` 只注入项目元数据（名称、lead、成员、目录、看板与 files 路径）及指向项目目录 `AGENTS.md` / `CONTEXT.md` 的引用，绝不复制其内容。
- 记忆命名空间：长期角色在项目内召回 `bot.memoryNamespace` + `project-<id>`；项目角色召回 `project-<id>` 与自身空间（`MemoryBootHook` 支持多命名空间）；归档不自动把项目记忆写入全局。
- 归档后的项目角色：`Bot` 记录保留（只读署名），禁止投递与 MCP 调用。
