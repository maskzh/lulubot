# Lulu Bot Protocol v13 规范（相对 v12 的增量）

- 状态：生效（2026-12-27，`protocol.Version = 13` 已落地）

本文档只描述 v13 相对 v12 的变化，其余全部沿用 `docs/protocol-v12.md`。决策依据见 `docs/adr-thread-as-work-item.md`（事项 = Thread，移除 BoardCard，看板只做协作总线）。

- §2、§3、§5 的新增能力在 ADR 的 Step 1 中以**纯加法**先在 v12 上引入（可选字段、新方法，老客户端忽略即可）。
- §4 的移除项在 Step 3 落地，同时把 `protocol.Version` 升到 `13`，继续严格相等校验，不提供 v12 兼容层。

> 术语更新（2026-12-27）：界面「话题」已改称「会话」，「默认话题」改称「主会话」，见 [adr-session-terminology.md](adr-session-terminology.md)；本文正文保留原词。

---

## 1. 握手

- `protocol.Version = 13`，`hello.protocolVersion` 必须为 `13`；版本不一致返回 `protocol_mismatch`，文案沿用 v12 的升级提示。

## 2. 模型变更

### 2.1 `Thread`

| 字段 | 类型 | 说明 |
| --- | --- | --- |
| `dispatchedByBotId?` | `string` | 新增。派单话题（`kind = "dispatch"`）的发起 Bot；只在创建时写入，存量不回填 |

### 2.2 移除

- `BoardCard`、`ProjectBoardSummary` 类型整体移除。

## 3. 请求变更

| `method` | `params` | 应答 | 说明 |
| --- | --- | --- | --- |
| `reopenThread` | `threadId: string` | `{"thread": Thread}` | 新增。只允许活跃项目中非默认的已关闭话题；已开放时幂等 |
| `listClosedThreads` | `projectId: string`, `cursor?: string`, `limit?: int` | `{"closedThreads": [Thread], "nextCursor"?: string}` | 新增。按 `(updatedAt desc, id asc)` 分页；`limit` 缺省 30、上限 100；`cursor` 为上一页最后一条的 `id`；排除系统后台话题 |

- 快照 `threads` 仍然只包含开放话题。关闭照旧经 `threads.removedIds` 下发，重新打开经 `threads.upserted` 下发。

## 4. 快照与事件变更（Step 3）

- `EngineSnapshot` 移除 `projectBoards`。
- `projects` 事件载荷只剩 `projects: [Project]`，只在项目元数据变化时广播。

## 5. MCP 工具变更

| 工具 | 变更 |
| --- | --- |
| `reply` | 新增 `close?: boolean`。只在「Bot 派单任务 + 本人的开放派单话题 + 活跃项目 + 无其他未完成任务」时生效；关闭不打断当前轮，终端在本轮结束后回收。条件不满足时 reply 照常成功，工具结果中提示已忽略 |
| `board_post` | 移除 `card` 参数，签名为 `{text}`，只写 `kind = "note"` |
| `board_snapshot` | 输出改为从 Thread 派生的「开放话题 + 未读」，格式见 ADR §5.5；Lead 看到用户话题时只有标题和状态 |
| `project_list` | 「看板卡片统计」改为「开放话题 / 工作中 / 等确认」计数 |

## 6. 看板日志

- `BoardEntry.kind` 的新写入取值：`root | dispatch | reply | note | feedback | subagent | read | wake | system`。
- 历史 `kind = "card"` 条目只读兼容：重放时不构建任何投影，只推进 `lastSeq` / 已读 / 预算 / 去重；在 `board_snapshot` 未读中按 note 渲染。
- `board-state.json` 中的 `cards` 字段读取时忽略，下次写回缓存时丢弃。

## 7. 归档

- 归档阻塞项只剩项目内阻塞中或运行中（含排队、`Run != nil`）的话题，不再统计卡片。
- 「绝不删除卡片 / 看板」改为「绝不删除或改写看板日志与对话记录」。
