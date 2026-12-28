# Lulu Bot Protocol v15 规范（相对 v14 的增量）

- 状态：生效（2026-12-28，`protocol.Version = 15` 与 `EngineProtocol.version = 15` 已落地）

本文档描述 v15 相对 v14 的变化，其余全部沿用 `docs/protocol-v14.md` 及更早版本。

## 1. 握手

- `protocol.Version = 15`，`hello.protocolVersion` 必须为 `15`；版本不一致返回 `protocol_mismatch`。不提供 v14 兼容层。

## 2. 模型变更：项目定时任务

- `BotSchedule` 新增可选字段 `projectId`（Go `*string` / Swift `String?`，JSON `projectId,omitempty`）。为空表示 Bot 级定时任务，非空表示项目级定时任务。
- SQLite 不新增列与外键，`projectId` 随 `schedules.body` JSON 持久化。
- `IsSystemBackground` 口径统一为：`(kind == schedule || kind == dispatch) && projectId 为空`。带 `projectId` 的定时会话是普通可见项目会话，不再算后台会话。

## 3. 执行会话与轮换语义

- 项目定时任务强制 `sessionMode = isolated`，禁止设置 `deliveryThreadId`；`deliveryThread` 不能再指向任何 `kind == schedule` 的会话。
- 项目定时会话写入 `projectId`，复用 `projectContextForThread` 注入项目目录、`AGENTS.md`、项目记忆与 MCP `ProjectID`；不带 `task_id` 的 `post` 落回本会话并计入未读。
- `sessionRotateRuns` 轮换统一为原地清空上下文：停止旧终端并更换底层 Agent 会话，保持 `threadId` 不变、历史消息保留、不关闭会话。

## 4. 不变量与生命周期

- 核心不变量：`enabled ⇒ 项目 active ∧ botId 是项目成员`。
- 写入入口（创建、更新、启用、立即执行）均校验项目 active 且执行 Bot 是活跃成员；创建后 `botId` / `projectId` 不可修改。
- 项目归档、移除成员、更换 Lead（旧 Lead 脱离成员）时同步暂停受影响的项目定时任务，递增暂停版本并作废旧批次未决投递；调度器触发前兜底校验不满足时自动暂停并在 `lastStatus` 写明原因，不发失败告警。
- Bot 归档导出排除项目定时任务；导入包含带 `projectId` 定时任务的归档直接以 `ErrInvalidArchive` 拒绝。

## 5. MCP 作用域与工具权限

- `schedule_*` 按调用方会话 `projectId` 自动判定作用域：非项目会话只操作 Bot 级任务，项目会话只操作本项目任务；项目会话 `schedule_list` 可见本项目全部任务及执行人，`schedule_create` 执行人默认调用方自己、仅项目 Lead 可通过可选参数 `bot` 指派本项目其他活跃成员，`schedule_update` / `schedule_delete` 仅执行人本人或项目 Lead 可操作。
- `board_post` / `board_snapshot` 工具组归属 `core`（仍仅在项目会话暴露）；定时会话白名单不变，项目定时会话自动获得看板读写，继续禁用 `bot_message_send` / `subagents` / `cards` / `schedules`。
