# Lulu Bot Protocol v16 规范（相对 v15 的增量）

- 状态：生效（2026-12-29，`protocol.Version = 16` 与 `EngineProtocol.version = 16` 已落地）

本文档描述 v16 相对 v15 的变化，其余全部沿用 `docs/protocol-v15.md` 及更早版本。

## 1. 握手

- `protocol.Version = 16`，`hello.protocolVersion` 必须为 `16`；版本不一致返回 `protocol_mismatch`。不提供 v15 兼容层。

## 2. 过程模型：以 `TaskStep` 为唯一事实源

- `TaskStep` 新增可选字段（均为 `omitempty`）：
  - `id`：工具调用 callID（Claude Code `tool_use_id` / AGY `toolCall.id` / Codex `tool_use_id` / Pi Extension `tool_use_id`，缺失时按动作匹配）。
  - `kind`：归一化动作类型，与 `BotActivity.kind` 枚举一致。
  - `detail`：动作展示参数（文件名、搜索词/路径、查询词/域名、子任务描述/角色、命令可读摘要等）。
  - `endedAt`：动作结束时间（收到 PostToolUse 写入）；进行中为空。
- `TaskStep.text` 保留但改为 `omitempty`，仅兼容磁盘历史旧数据；服务端不再拼装过程文案。
- 引擎按 `callID` 对 Start/End 做无序幂等 upsert：Post 先于 Pre 时直接写入 `endedAt == createdAt` 的已结束步骤；缺 `callID` 时以 `kind + detail` FIFO 匹配本轮最早未结束步骤，匹配不上只刷新实时行不伪造步骤。
- 时间统一取引擎收到 Hook 的时间；步数按任务递增（followup 续计，新任务从 1 开始）。
- 计步口径：算作一步 ⇔ 写入一条 `TaskStep`；`preparingReply`、`update_steps`、`manage_task` 不计步也不写步骤。
- `foregroundCommand` 不再写入 `TaskStep`，仅保留实时行兜底。

## 3. `BotActivity` 并行工具数

- `BotActivity` 新增可选字段 `activeCount`（`omitempty`）：本轮 `turnStartedAt` 之后开始且 `endedAt` 为空的并行进行中工具数，仅大于 1 时填写。

## 4. Hook 归一化与兼容

- 服务端入口按 Agent `integration`（claudeCode / codex / agy / pi）分派翻译为统一 `HookEvent`；`ModelSelect`、`PreInvocation` 等只携带 model/session 的事件归一化为 None 事件。
- Pi Extension 补传 `tool_use_id: event.toolCallId`，并直接上报原始工具名，由 Go 端统一翻译。
- 客户端对 `TaskStep.kind` / `BotActivity.kind` 采用宽松解码：未知 kind 回落为 `callingTool`（存在 `text` 时展示 `text`），不因未知枚举导致整条任务解码失败。
