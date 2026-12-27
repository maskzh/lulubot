# Lulu Bot Protocol v11 规范（语言中立线协议）

本文档定义 Lulu Bot 客户端（macOS App、iOS App、CLI、MCP/Hook 工具）与服务端（`lulubot server`）之间的 **Protocol v11** 线协议规范。Protocol v11 在 v10 显式 JSON-RPC 2.0 风格帧结构基础上，将网页 / 图片 / 视频及扩展类型的生成内容统一为 `generatedContents` 快照与事件、`deleteGeneratedContent` 方法与开放 `kind` 的 `GeneratedContentMeta` 模型，确保 Swift 与 Go 跨语言 100% 互通。

> 术语更新（2026-12-27）：界面「话题」已改称「会话」，「默认话题」改称「主会话」，见 [adr-session-terminology.md](adr-session-terminology.md)；本文正文保留原词。

---

## 1. 传输层与帧边界

### 1.1 协议版本
- 当前协议版本号：`11`（`EngineProtocol.version = 11`）。
- 客户端建连后发送的首帧（远程连接强制首帧）应为 `id = 0` 的 `hello` 请求。
- 服务端校验 `params.protocolVersion == 11`；若版本不一致，返回 `error`（`code = "protocol_mismatch"`），远程连接随即由服务端主动关闭。

### 1.2 本机传输（Unix Domain Socket）
- 默认路径：`$LULUBOT_HOME/run/server.sock`（未设置 `LULUBOT_HOME` 时为 `~/.lulubot/run/server.sock`），文件权限 `0600`。
- 单实例互斥锁：`<server.sock>.lock`（权限 `0600`，进程存活期间持有 `flock(LOCK_EX | LOCK_NB)`）。
- 帧切分：**NDJSON**（每帧为单行 UTF-8 JSON，不含内部换行，末尾紧跟 `0x0A` `\n`；空行忽略）。

### 1.3 远程传输（WebSocket + 同端口 HTTP 沙箱）
- 默认端口：`7788`（`EngineProtocol.defaultPort`），单帧上限 `64 MiB`（`64 << 20`）。
- WebSocket 握手路径：`GET /v1`。升级成功后，每条 WebSocket Text Frame（入站同时兼容 Binary Frame）承载一帧完整 UTF-8 JSON。
- 同端口 HTTP 请求分流：
  - `/generated-content/<id>[/v<N>][/<path>]`（仅 `GET` / `HEAD`，其它方法回 `405 Method Not Allowed`）：统一托管 `<LULUBOT_HOME>/generated-content/<id>/` 生成内容（`meta.json` + `v<N>/`），按文件 MIME 流式返回并支持 HTTP Range（`Accept-Ranges: bytes`、`206 Partial Content`、`Content-Range`），视频播放拖动无需整文件读入内存；缺少目录尾斜杠（`/generated-content/<id>` 或 `/generated-content/<id>/v<N>`）时返回 `301 Moved Permanently` 重定向补齐尾斜杠。`kind=web` 的网页响应额外附带严格沙箱头，错误文本响应同样携带：
    - `Content-Security-Policy: sandbox allow-scripts allow-downloads allow-popups allow-forms; default-src 'unsafe-inline' 'unsafe-eval' data: blob: http: https:; connect-src 'none'; form-action 'none';`
    - `X-Content-Type-Options: nosniff`
    - `Referrer-Policy: no-referrer`
    - `Cache-Control: no-store`
  - 其余非 `/v1` WebSocket 升级请求一律返回 `426 Upgrade Required`（`Content-Length: 0`, `Connection: close`）。
- 远程鉴权约束：远程连接在完成 `hello` 握手前发送任何其它方法请求，服务端立即返回 `error`（`code = "unauthenticated"`, `message = "未握手"`）并关闭连接。

---

## 2. 编码与前向兼容规则

1. **时间戳（Date / Time）**：
   - 线协议中**所有**时间字段统一编码为 **RFC3339 / ISO-8601 UTC 字符串**（如 `"2026-12-15T09:40:01Z"` 或带小数秒 `"2026-12-15T09:40:01.123Z"`）。
   - **严禁**在线协议中使用 Apple 参考时间（2001-01-01）浮点数或 Unix 秒数。
   - 编码器必须保留亚秒精度（至少毫秒级，如 `.123Z` 或 `.123456Z`），以保证 `markUnread` 回退 `0.001s` 后的游标跨端不丢精度；解码器必须同时接受带小数秒与不带小数秒的 RFC3339 字符串（含 `Z` 或 `±HH:MM` 时区偏移）。
   - *注：磁盘持久化文件 `~/.lulubot/state/read-cursors.json` 为保持存量磁盘格式零迁移兼容，仍按 `[String: Double]` Unix 秒浮点数读写；进入线协议（`snapshot.readCursors`、`readCursors` 事件、`markRead.at`）时统一转换为 RFC3339 字符串。其余磁盘 JSON 文件（`bots.json`、`tasks.json`、`history.jsonl` 等）落盘时间保持整秒 UTC RFC3339（`"YYYY-MM-DDTHH:MM:SSZ"`）以兼容存量 Swift `BotStore`。*
2. **二进制数据（Binary / Data）**：
   - 统一编码为标准 **Base64 字符串**（RFC 4648 Standard Encoding，带 `=` 填充），涵盖 `hook.payload`、`statusLine.payload`、`uploadFile.data`、`transcribeAudio.audio` 及 `fileChunk.data`。
3. **集合与可选字段**：
   - 非可选数组与字典必须编码为 `[]` 与 `{}`，不得输出 `null`。
   - 可选字段（标 `?`）为 `nil` 时省略该键或设为 `null`（例外：`EngineReply.mcpSession(nil)` 必须显式保留键 `"mcpSession": null` 以区分空对象 `{}` 的 `ok` 应答）。
4. **未知字段与未知事件降级规则**：
   - **未知字段**：客户端与服务端解码任意帧、`params`、`result`、`data` 或领域模型时，遇到不认识的 JSON 字段必须**静默忽略**。
   - **未知枚举值**：`AgentIntegration` 遇到未知字符串回退为 `"codex"`；`Bot.disabledToolGroups` 遇到未知工具组名自动跳过。
   - **未知事件**：客户端收到不认识的 `event` 名称时**静默忽略**事件内容（不抛错、不断连），但若帧中包含有效 `seq`，仍将本地 `EventCursor.seq` 更新为该 `seq`。
   - **未知或未实现方法**：服务端收到未知 `method` 返回 `error.code = "unknown_method"`；收到当前里程碑尚未实现的写操作返回 `error.code = "not_implemented"`。

---

## 3. 顶层帧结构

### 3.1 请求帧（Client → Server，`ClientFrame`）

```json
{
  "id": 1,
  "method": "taskHistory",
  "params": {
    "conversationId": "bot-1",
    "beforeTaskId": "20261215-090000-abcdef",
    "limit": 50
  }
}
```
- `id` (`int`): 请求序号。`hello` 握手与替换旧实例的 `stopServer` 控制帧固定使用 `0`；常规业务请求从 `1` 单调递增。
- `method` (`string`): 显式方法名。
- `params` (`object`, 可选): 扁平命名参数对象；无参方法编码为 `{}`，解码时缺省或 `null` 等价于 `{}`。

### 3.2 应答帧（Server → Client，`ServerFrame.reply`）

成功应答：
```json
{
  "id": 1,
  "result": {}
}
```

失败应答：
```json
{
  "id": 1,
  "error": {
    "code": "not_implemented",
    "message": "method createBot is not implemented in M1"
  }
}
```
- `id` (`int`): 对应请求帧的 `id`。
- `result` (`object`): 成功返回载荷（与 `error` 互斥）。
- `error` (`object`): 失败错误对象（与 `result` 互斥），包含：
  - `code` (`string`): 机器可读错误码（标准码：`protocol_mismatch`、`unauthenticated`、`unauthorized`、`cursor_expired`、`invalid_params`、`not_found`、`not_implemented`、`unknown_method`、`failed`）。
  - `message` (`string`): 面向日志或客户端提示的可读错误描述。

### 3.3 事件帧（Server → Client，`ServerFrame.event`）

```json
{
  "event": "toast",
  "seq": 42,
  "data": {
    "message": "已开启新话题",
    "conversationId": "bot-1"
  }
}
```
- `event` (`string`): 显式事件名。
- `seq` (`int`): 服务端 `EventLog` 分配的单调递增序号（从 `1` 开始）。
- `data` (`object`): 扁平命名字段载荷。

### 3.4 反向调用帧（Server → Mac App Client，`ServerFrame.invoke`）

当服务端需要在线的 macOS 主应用代为执行依赖 TCC 权限的系统能力（或打开本机 Rex 会话）时下发：
```json
{
  "invoke": {
    "id": "act-9b2f1c",
    "action": "open_in_rex",
    "arguments": {
      "subagent": "sub-worker-a1b2"
    },
    "botId": "bot-1",
    "botName": "Lulu",
    "createdAt": "2026-12-15T09:40:01.000Z"
  }
}
```
客户端执行完毕后，通过普通请求 `method = "macResult"` 回传 `SystemActionResponse`。

---

## 4. 请求方法全集（`EngineRequest`）

| `method` | `params` 字段 | 成功 `result` 形态 | 阶段 |
| --- | --- | --- | --- |
| `hello` | `protocolVersion: int`, `build: string`, `client: "app"\|"mobile"\|"tool"`, `token?: string` | `{"protocolVersion": int, "build": string}` | **M1** |
| `snapshot` | `{}` | `{"snapshot": EngineSnapshot, "cursor": EventCursor}` | **M1** |
| `resume` | `epoch: string`, `seq: int` | `{}`（补发缓冲事件 + `rexInstalled` 事件后返回；过期返回 `cursor_expired` 错误） | **M1** |
| `taskHistory` | `conversationId: string`, `beforeTaskId?: string`, `limit: int` | `{"tasks": [DispatchTask], "surfaces": [BotSurface], "hasMore": bool}` | **M1** |
| `searchMessages` | `query: string`, `conversationId?: string`, `limit?: int`（默认 50，上限 200） | `{"conversations": [{"conversationId": string, "name": string, "isGroup": bool, "totalHits": int, "hits": [{"taskId": string, "followUpId?: string, "postIndex?: int, "role": "user"\|"bot", "kind": "prompt"\|"followup"\|"post"\|"reply", "sender"?: string, "text": string, "createdAt": Timestamp}]}], "totalHits": int, "hasMore": bool}`（文本子串匹配，覆盖活跃任务、history.jsonl 与 topics/*.jsonl 归档；`sender` 为发言 Bot 名称，仅 Bot 消息携带，用户消息省略；`postIndex` 为过程消息在任务中的序号，仅 `kind = "post"` 携带） | **M1** |
| `readFile` | `path: string`, `offset: int`, `length: int` | `{"data": "<base64>", "totalSize": int}` | **M1** |
| `uploadFile` | `uploadId: string`, `name: string`, `offset: int`, `data: "<base64>"`, `isLast: bool` | 非末块 `{}`；末块 `{"text": "<serverPath>"}` | **M1** |
| `reload` | `{}` | `{}` | **M1** |
| `markRead` | `conversationId: string`, `at: "<RFC3339>"` | `{}` | **M1** |
| `markUnread` | `conversationId: string` | `{}` | **M1** |
| `setConversationPinned` | `conversationId: string`, `pinned: bool` | `{}` | **M1** |
| `stopServer` | `{}` | `{}`（刷出应答后只退出 server 进程） | **M1** |
| `shutdown` | `{}` | `{}`（刷出应答后彻底退出） | **M1** |
| `refreshBotStates` | `{}` | `{}` | M2 |
| `updateServerSettings` | `settings: ServerSettings` | `{}` | M2 |
| `updateBot` | `bot: Bot` | `{}` | M2 |
| `deleteBot` | `bot: Bot`, `purgeData?: bool` | `{}` | M2 |
| `resetBotContext` | `bot: Bot` | `{}` | M2 |
| `switchBotAgent` | `bot: Bot`, `agent: ExternalAgent` | `{}` | M2 |
| `createLead` | `agent: ExternalAgent` | `{"bot": Bot}` | M2 |
| `makeLead` | `bot: Bot` | `{}` | M2 |
| `createBot` | `agent: ExternalAgent` | `{"bot": Bot}` | M2 |
| `updateAgent` | `agent: ExternalAgent` | `{}` | M2 |
| `removeAgent` | `agent: ExternalAgent` | `{}` | M2 |
| `stopSubagent` | `name: string` | `{}` | M2 |
| `tailnetStatus` | `{}` | `{"tailnetStatus": TailnetStatus}` | M3 |
| `tailnetLogout` | `{}` | `{}` | M3 |
| `openInRex` | `bot: Bot`, `subagentName?: string` | `{}` | M2 |
| `answerBlocked` | `bot: Bot`, `text: string` | `{}` | M2 |
| `respondToPermission` | `bot: Bot`, `allow: bool` | `{}` | M2 |
| `submitSurfaceAction` | `surface: BotSurface`, `actionName: string`, `context?: {string: A2UIValue}`, `data?: {string: A2UIValue}` | `{}` | M2 |
| `dismissSurface` | `surface: BotSurface` | `{}` | M2 |
| `dispatchUserMessage` | `bot: Bot`, `prompt: string`, `displayPrompt: string`, `segments?: [MessageSegment]`, `attachments?: MessageAttachments`, `sendNow?: bool` | `{}` | M2 |
| `retryTask` | `task: DispatchTask` | `{}` | M2 |
| `cancelTask` | `task: DispatchTask` | `{}` | M2 |
| `stopConversation` | `conversationId: string` | `{}` | M2 |
| `createGroup` | `name: string`, `memberIds: [string]` | `{"group": BotGroup}` | M2 |
| `deleteGroup` | `group: BotGroup` | `{}` | M2 |
| `renameGroup` | `group: BotGroup`, `name: string` | `{}` | M2 |
| `removeMember` | `bot: Bot`, `group: BotGroup` | `{}` | M2 |
| `postGroupMessage` | `groupId: string`, `prompt: string`, `segments?: [MessageSegment]`, `attachments?: MessageAttachments` | `{}` | M2 |
| `runScheduleNow` | `schedule: BotSchedule` | `{}` | M3 |
| `toggleScheduleEnabled` | `schedule: BotSchedule` | `{}` | M3 |
| `deleteSchedule` | `schedule: BotSchedule` | `{}` | M3 |
| `updateIMChannel` | `config: IMChannelConfig`, `bot: Bot` | `{}` | M3 |
| `removeIMChannel` | `id: string`, `bot: Bot` | `{}` | M3 |
| `testIMConnection` | `config: IMChannelConfig` | `{"imTest": IMTestResult}` | M3 |
| `mcpSession` | `botId?: string`, `cwds: [string]`, `sessionKey?: string` | `{"mcpSession": MCPSession \| null}` | M2 |
| `mcpCall` | `botId: string`, `sessionKey?: string`, `tool: string`, `arguments: string` | `{"text": string}` | M2 |
| `hook` | `botId: string`, `sessionKey?: string`, `payload: "<base64>"` | `{}` | M2 |
| `statusLine` | `botId: string`, `sessionKey?: string`, `payload: "<base64>"` | `{}` | M2 |
| `refreshBotUsage` | `botId: string` | `{}` | M2 |
| `macResult` | `id: string`, `ok: bool`, `output: string` | `{}` | M2 |
| `transcribeAudio` | `audio: "<base64>"` | `{"text": string}` | M3 |
| `secretStatus` | `name: string` | `{"secretStatus": SecretStatus}` | M3 |
| `setSecret` | `name: string`, `value?: string` | `{"secretStatus": SecretStatus}` | M3 |
| `deleteGeneratedContent` | `id: string` | `{}`（删除 `generated-content/<id>/` 并广播 `generatedContents` 事件） | M2 |

---

## 5. 应答载荷结构（`EngineReply`）

每种成功应答的 `result` 拥有互不重叠的特征键集合，支持无请求上下文的无状态反序列化：

| `EngineReply` 分支 | `result` / `error` JSON 结构 |
| --- | --- |
| `.ok` | `"result": {}` |
| `.hello(protocolVersion, build)` | `"result": {"protocolVersion": 11, "build": "1234-1700000000"}` |
| `.snapshot(snapshot, cursor)` | `"result": {"snapshot": { ... }, "cursor": {"epoch": "...", "seq": 0}}` |
| `.fileChunk(data, totalSize)` | `"result": {"data": "<base64>", "totalSize": 1024}` |
| `.bot(bot)` | `"result": {"bot": { ... }}` |
| `.group(group)` | `"result": {"group": { ... }}` |
| `.imTest(result)` | `"result": {"imTest": {"botDisplayName": "Lulu", "detail": "..."}}` |
| `.mcpSession(session)` | `"result": {"mcpSession": { ... }}` 或 `"result": {"mcpSession": null}` |
| `.text(value)` | `"result": {"text": "..."}` |
| `.tailnetStatus(status)` | `"result": {"tailnetStatus": {"state": "disabled"}}` |
| `.taskHistory(page)` | `"result": {"tasks": [...], "surfaces": [...], "hasMore": false}` |
| `.searchMessages(page)` | `"result": {"conversations": [...], "totalHits": 0, "hasMore": false}` |
| `.secretStatus(status)` | `"result": {"secretStatus": {"isConfigured": true, "source": "env"}}` |
| `.failure(message)` | `"error": {"code": "failed", "message": "..."}`（客户端映射为 `.failure(error.message)`） |

---

## 6. 事件全集（`EngineEvent`）

所有事件帧格式统一为 `{"event": "<name>", "seq": <int>, "data": { ... }}`（无 `seq` 的单事件编码为 `{"event": "<name>", "data": { ... }}`）：

| `event` | `data` 字段 | 说明 |
| --- | --- | --- |
| `bots` | `bots: [Bot]` | 全量 Bot 列表替换 |
| `agents` | `agents: [ExternalAgent]` | 全量外部 Agent 列表替换 |
| `installedAgents` | `agentIds: [string]` | 宿主机已安装的 Agent ID 列表 |
| `groups` | `groups: [BotGroup]` | 全量群聊列表替换 |
| `tasks` | `tasks: [DispatchTask]` | 最近任务窗口整份替换（仅无法用增量表达时使用） |
| `tasksChanged` | `upserted: [DispatchTask]`, `removedIds: [string]` | 任务窗口增量变更（`TaskDelta`） |
| `taskSteps` | `task: DispatchTask` | 单条任务仅 `steps` 过程步骤追加 |
| `surfaces` | `surfaces: [BotSurface]` | A2UI 交互卡片列表替换 |
| `schedules` | `schedules: [BotSchedule]` | 定时任务列表替换 |
| `botStatuses` | `botStatuses: {string: BotRuntimeStatus}` | 各 Bot 运行态字典替换 |
| `sessionTitles` | `sessionTitles: {string: string}` | 各 Bot 会话标题字典替换 |
| `botActivities` | `botActivities: {string: BotActivity}` | 各 Bot 实时过程活动字典替换 |
| `subagents` | `subagentsByBot: {string: [SubagentTerminalInfo]}` | 各 Bot 子代理终端列表替换 |
| `scheduleSessionStatuses` | `scheduleSessionStatuses: {string: BotRuntimeStatus}` | 各独立定时会话运行态替换 |
| `imStatuses` | `imStatuses: [IMChannelStatusEntry]` | 各 Bot IM 渠道连接状态列表替换 |
| `serverSettings` | `serverSettings: ServerSettings` | 服务端设置替换（远程访问、Bark 开关与语音转文字提供商） |
| `sharedSkills` | `sharedSkills: [string]` | 共享技能目录名列表替换 |
| `readCursors` | `readCursors: {string: "<RFC3339>"}` | 各会话已读游标替换 |
| `rexInstalled` | `isRexInstalled: bool` | 宿主机 Rex 可用性变化 |
| `speechRecognitionAvailable` | `speechRecognitionAvailable: bool` | 语音识别可用性变化 |
| `botModels` | `botModels: {string: string}` | 各 Bot 主会话当前模型名替换 |
| `botUsages` | `botUsages: {string: BotUsage}` | 各 Bot 上下文与配额用量替换 |
| `generatedContents` | `generatedContents: [GeneratedContentMeta]` | 全量生成内容列表替换（网页 / 图片 / 视频及扩展类型） |
| `notify` | `botId: string`, `conversationId?: string`, `notification: BotNotificationKind` | 触发客户端通知提醒 |
| `clearNotifications` | `botId: string` | 清除指定会话系统通知 |
| `toast` | `message: string`, `conversationId?: string` | 轻量提示（`conversationId` 缺省或 `null` 表示全局提示） |

---

## 7. 核心领域模型与带标签联合体（Tagged Unions）

### 7.1 `EngineSnapshot`
```json
{
  "bots": [],
  "agents": [],
  "groups": [],
  "tasks": [],
  "surfaces": [],
  "schedules": [],
  "botStatuses": {},
  "sessionTitles": {},
  "botActivities": {},
  "subagentsByBot": {},
  "scheduleSessionStatuses": {},
  "imStatuses": [],
  "serverSettings": { ... },
  "sharedSkills": [],
  "installedAgentIds": ["claude-code", "codex"],
  "readCursors": {"bot-1": "2026-12-15T09:40:01.000Z"},
  "isRexInstalled": true,
  "botModels": {"bot-1": "gpt-5.4"},
  "botUsages": {},
  "homeDirectory": "/Users/alice",
  "speechRecognitionAvailable": false,
  "generatedContents": []
}
```
- `imStatuses` 统一编码为结构体数组 `IMChannelStatusEntry`（避免非字符串键字典被编成键值交替数组）：
  ```json
  {"botId": "bot-1", "channelId": "feishu", "status": {"state": "connected", "botDisplayName": "Lulu"}}
  ```

### 7.2 带标签联合体（消除了 Swift 合成枚举格式的类型）

1. **`IMConnectionState`**：
   - `{"state": "disconnected"}`
   - `{"state": "connecting"}`
   - `{"state": "connected", "botDisplayName"?: "Lulu"}`
   - `{"state": "failed", "message": "invalid app_secret"}`

2. **`TailnetStatus`**：
   - `{"state": "disabled"}`
   - `{"state": "starting"}`
   - `{"state": "needsLogin", "authURL": "https://login.tailscale.com/..."}`
   - `{"state": "running", "dnsName": "mac-lulubot.tail.ts.net", "address"?: "100.64.0.1", "keyExpiry"?: "<RFC3339>", "relay"?: "tok", "peerCount"?: 3}`
   - `{"state": "failed", "message": "..."}`（解码时同时兼容 `"state": "error"`）

3. **`SubagentElapsed`**：
   - `{"type": "working", "since": "<RFC3339>"}`
   - `{"type": "stopped", "seconds": 42}`

4. **`BotNotificationKind`**：
   - `{"kind": "reply", "summary": "..."}`
   - `{"kind": "taskFailed", "reason": "..."}`
   - `{"kind": "question", "title": "..."}`
   - `{"kind": "blocked", "prompt"?: {"kind": "permission"|"question"|"auth"|"unknown", "message"?: "..."}}`
   - `{"kind": "subagentBlocked", "subagentName": "sub-1", "message"?: "..."}`
   - `{"kind": "scheduleFailed", "scheduleId": "sched-1", "scheduleName": "日报", "reason": "..."}`
   - `{"kind": "scheduleSessionBlocked", "prompt"?: {"kind": "...", "message"?: "..."}}`
   - `{"kind": "scheduleSessionError", "message": "..."}`

5. **既有已采用显式标签的类型（与磁盘格式保持一致）**：
   - `MessageSegment`：`{"type": "text", "text": "..."}` 或 `{"type": "token", "token": InlineToken}`
   - `ScheduleKind`：`{"type": "cron", "expression": "0 9 * * *"}` 或 `{"type": "once", "fireAt": "<RFC3339>"}`
   - `ScheduleRunStatus`：`{"type": "triggered"}` 或 `{"type": "failed", "message": "..."}`

### 7.3 持久化结构体字段清单（与 `~/.lulubot` 磁盘 100% 同构）

- **`Bot`**（`state/bots.json`）：`id`, `name`, `agentId`, `workspacePath`, `herdrSessionName`, `memoryNamespace`, `enabledMCPs: [string]`, `enabledSkills: [string]`, `createdAt: RFC3339`, `summary?`, `avatar?`, `isLead: bool`, `hasConversation: bool`, `sessionId?`, `hotKey?: {keyCode: uint32, modifiers: uint32, display: string}`, `imChannels: [IMChannelConfig]`, `disabledToolGroups: [string]`, `scheduleAgentId?`。
- **`ExternalAgent`**（`config/agents.json` 仅存与内置不同的项）：`id`, `name`, `command: [string]`, `resumeCommand?: [string]`, `integration: "claudeCode"|"codex"|"agy"|"pi"`, `isBuiltin: bool`。
- **`BotGroup`**（`state/groups.json`）：`id`, `name`, `memberIds: [string]`, `createdAt: RFC3339`, `seenIds: {string: [string]}`。
- **`DispatchTask`**（`state/tasks.json` 及 `history.jsonl`）：`id`, `botId`, `botName`, `prompt`, `displayPrompt?`, `segments?: [MessageSegment]`, `fromBotId?`, `senderBotId?`, `imSource?: IMMessageSource`, `groupId?`, `attachments?: MessageAttachments`, `createdAt: RFC3339`, `completedAt?: RFC3339`, `status: "queued"|"running"|"completed"|"failed"|"cancelled"|"contextReset"`, `followUps: [TaskFollowUp]`, `reply?: TaskReply`, `postReplies: [TaskReply]`, `label?`, `isSystemEvent: bool`, `steps: [TaskStep]`, `awaitTurnAfter?: int`, `replyReminded: bool`, `errorMessage?`, `agentId?`, `agentName?`, `integration?`, `agentSessionId?`, `cwd?`。
- **`BotSurface`**（`state/surfaces.json`）：`id`, `botId`, `taskId?`, `imSource?`, `imMessageId?`, `mode: "blocking"|"interactive"`, `status: "active"|"resolved"|"dismissed"`, `title?`, `components: [{string: A2UIValue}]`, `data?: {string: A2UIValue}`, `lastAction?: {name, context?, data?, timestamp: RFC3339}`, `imReplyText?`, `createdAt: RFC3339`, `updatedAt: RFC3339`。
- **`BotSchedule`**（`state/schedules.json`）：`id`, `botId`, `name`, `kind: ScheduleKind`, `prompt`, `sessionMode: "isolated"|"main"`, `enabled: bool`, `createdAt: RFC3339`, `lastFiredAt?: RFC3339`, `nextFireAt?: RFC3339`, `lastStatus?: ScheduleRunStatus`, `fireCount: int`, `maxRuns?: int`, `sessionRotateRuns?: int`, `sessionEpoch: int`, `sessionRuns: int`。
- **`ServerSettings`**（`config/server.json`）：`enableRemoteAccess: bool`, `barkPushEnabled: bool`, `speechToTextProvider: "deepseek" | "magpie"`, `deepseekEnabled: bool`, `deepseekBaseURL: string`, `magpieEnabled: bool`, `magpieBaseURL: string`（两个扩展单元的 Base URL 留空用默认地址；DeepSeek 拼 `/tools/asr`，Magpie 网关根地址拼 `/v1/audio/transcriptions`；Bot 可选工具组新增 `magpieImage` / `magpieVideo` / `magpieSearch`，仅在 Magpie 扩展启用时由 MCP 工具清单提供）。语言、字号、快捷键与能力开关等属于客户端本地偏好（各端 `UserDefaults` 的 `LuluBotClientPreferences`），不在协议内传输；DeepSeek API Key、Magpie 语音转文字 API Key 与 Bark 推送地址 / 加密密钥经 `secretStatus` / `setSecret` 按密钥名 `DEEPSEEK_API_KEY` / `MAGPIE_API_KEY` / `BARK_PUSH_URL` / `BARK_ENCRYPTION_KEY` 管理，永不回传明文。
- **`GeneratedContentMeta`**（`generated-content/<id>/meta.json`）：`id`, `kind`（开放字符串，必填，已知 `web` / `image` / `video`，未知类型原样保留）, `title`, `description?`, `botId?`, `botName?`, `source?: {type: string, tool?: string, prompt?: string, model?: string}`, `currentVersion: int`, `versions: [{version: int, createdAt: RFC3339, entryFile: string, fileCount: int, totalBytes: int, mimeType?: string, width?: int, height?: int, durationMs?: int}]`, `createdAt: RFC3339`, `updatedAt: RFC3339`。列表按 `updatedAt` 倒序；网页保留多版本，图片 / 视频等固定 v1 每次生成新内容。
