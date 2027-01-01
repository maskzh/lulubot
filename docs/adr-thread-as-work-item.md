# ADR：事项 = Thread，移除 BoardCard，看板只做协作总线

- 状态：已采纳（用户 2026-12-27 拍板「OK 落地吧」）
- 作者：Claude（架构师）｜发起：Lumi
- 修订对象：`docs/rfc-projects-and-threads.md`（§2.1 / §3.1 / §4 / §5.3 / §6.5 / §7.2）、`docs/protocol-v12.md`（§3.3 / §4 / §9）、新增 `docs/protocol-v13.md`
- 分支：`feat/project-thread-as-work-item`

> 术语更新（2026-12-27）：界面「话题」已改称「会话」，「默认话题」改称「主会话」，见 [adr-session-terminology.md](adr-session-terminology.md)；本文正文保留原词。

---

## 1. 背景与实证

2026-12-27 用户真机高强度使用「项目」一上午后反馈：项目这一块的信息架构有很大问题。具体有三点：「进展」和「话题」是两套各自独立的列表；项目页像套了一层壳的单聊；「谁在聊」和「聊哪件事」绑得太紧。

本项目 `prj-e3096196a0` 的 `board.jsonl` 实测：

| 现象 | 数据 |
| :--- | :--- |
| 卡片负责人 | 7 张卡的 `ownerBotId` **全是 Lead 自己** |
| 卡片绑定话题 | 7 张卡的 `threadId` **全是同一条**用户↔Lead 话题 |
| 真实派单 | 整块板只有 3 条 `dispatch`，执行主要靠子代理 |

结论：BoardCard 原本设计成「Lead 派单给成员时的协调账本」（RFC §2.1「领卡即绑定话题」），实际退化成了「Lead 手工记的用户需求流水账」，又被投影到前台当「进展」用。用户点 5 张卡跳回同一条对话、卡片显示「已完成」而话题显示「工作中」，这些都是结构造成的必然结果，不是偶发 bug。

## 2. 根因

**三轴 `Bot × Thread × Project` 是对的。缺陷在于「用户要办的一件事（事项）」没有唯一的位置，被 Thread 和 BoardCard 各占一半**：RFC §3.1 任务层本身就写着「话题首条消息 / 看板卡片」。

卡片的 4 个状态在 Thread 侧都已经有对应，并且都能实时算出来：

| 卡片状态 | Thread 侧等价 | 来源 |
| :--- | :--- | :--- |
| `todo` | 有排队任务 | `tasks`（运行时） |
| `doing` | 工作中 | `threadStatuses`（运行时） |
| `blocked` | 等用户确认 | `threadStatuses = blocked`（运行时） |
| `done` | 话题已关闭 | `Thread.Status = closed`（持久化） |

让 Agent 手工维护第二份状态，两份必然会漂移。入口也起了放大作用：点项目会落到 Lead 已有的话题（`projectResumeThread`），默认路径就是把所有事都塞进同一条话题。

## 3. 决策

1. **事项 = Thread。** 项目里面向用户只有 Thread 这一种对象。项目主页就是该项目的话题列表（对齐 Claude Projects），点进去就是纯粹的聊天页。
2. **彻底移除 BoardCard**：工具参数、写前校验、投影、协议字段、客户端模型、UI 全部删除，不保留只给后台用的账本。理由：只要有写入口就会有人写，写了就会和 Thread 状态漂移；实测也表明 Lead 不需要卡片也能完成派单。
3. **看板保留，只做协作总线。** `board.jsonl` 继续承载 dispatch / reply / root / note / feedback / subagent / read / wake / system，星型拓扑、唤醒预算、熔断、注入、已读全部不动。
4. **关闭 = 事项完成，只能显式触发；资源回收与状态无关。** 空闲回收只停终端，不再改变项目话题的 open/closed。

不选的方案：

- 只改 UI、不动模型：两套状态源还在，Lead 也会继续建卡。
- 强制 1 Card = 1 Thread：一对一就是纯重复，还要双写同步。

## 4. 不变量（评审与实现都以此为准）

1. 项目内任何界面都看不到「卡片 / 进展卡」这类概念；项目主页的每一行只进入**它自己那条**话题，不存在多行跳到同一话题的情况。
2. 事项状态只有一个来源：持久化的 `Thread.Status`（open/closed）加上运行时的 `threadStatuses` / 排队任务。任何 Agent 都不手工维护进度状态。
3. 会话只有两种关闭方式：用户（`closeThread`），或负责 Bot 在**派单会话**上 `reply` 回传完成时自动关闭（缺省回传即关，显式 `close=false` 保持开放）。空闲回收、归档、重启对账都不改变项目会话的 open/closed。
4. 看板中没有任何可变的投影实体。`board.jsonl` 只追加，从不改写历史。
5. 对话记录只有两方（用户 ↔ 某个 Bot 的一条 Thread）这条硬规则不变。Lead 通过 `board_snapshot` 只能看到用户话题的标题和状态，看不到正文摘要。
6. 新建话题采用懒创建：首条消息发出时才 `createThread`，不会留下空话题。

## 5. 精确契约

### 5.1 Thread 新增字段

```go
// DispatchedByBotID 派单话题的发起 Bot（Kind=dispatch 创建时写入，用于界面显示「Lumi → Claude」；其余种类为空）。
DispatchedByBotID *string `json:"dispatchedByBotId,omitempty"`
```

- 写入点只有一处：`engine_mcp_bots.go` 中 `bot_message_send` 新建派单话题时，取 `callerBot.ID`。
- 零迁移：存量派单话题不回填，客户端为空时只显示成员名。
- 发起方等于负责成员（Bot 给自己开话题）时，客户端只显示一个名字。

### 5.2 `reply` 可选参数 `close`（三态语义）

```text
reply(task_id: string, text: string, title?: string, close?: boolean)
close：可选，三态语义：
- 不传（缺省）：派单会话满足全部四条件时自动关闭（回传即关），工具结果追加「已关闭本会话。」；不满足条件（用户任务、主会话、还有其他未完成任务、归档项目等）时静默保持开放，不追加忽略提示。
- close=false：不关闭，也不追加关闭或忽略提示（需要保持开放继续补充回复时显式传入）。
- close=true：按四条件校验，满足则关闭并追加「已关闭本会话。」；不满足时 reply 本身照常成功，工具结果追加「本会话不满足关闭条件，已忽略 close：<原因>」。
```

关闭条件（全部满足才关闭）：

1. 该任务是 Bot 发来的派单（`task.FromBotID != nil`）。**用户发起的任务不能被 Bot 关闭**，避免用户还没读的回复随会话关闭而从列表里消失。
2. `task.ThreadID` 对应的会话 `Kind = dispatch`，`BotID = 调用方`，状态为 open。
3. 会话为非项目会话，或所属项目处于活跃状态（`projectThreadActiveLocked`）。
4. 该会话上除本任务外没有其他排队或运行中的任务。
5. 该会话上没有运行中的子代理（含 `subagent_start` 刚启动成功、尚未被下一次 `refreshSubagents` 观测覆盖的子代理），避免异步子代理尚未收尾时误关会话导致对账剔除并误杀子代理。

执行语义：

- reply 落盘后，在同一主循环临界区内把 `Thread.Status` 置为 `closed` 并广播 `threads.removedIds`。
- **不打断当前轮**：不同步停止终端。当前代次的终端在本轮结束（Stop Hook / 进入 idle）后停止；兜底由空闲回收处理「已 closed 但 `Run != nil`」的会话。
- 非项目派单会话（系统后台会话）维持现有空闲回收自动关闭的行为，不受影响。
- **已关闭派单会话可复用**：发起方再次调用 `bot_message_send(thread=<threadId>)` 时会自动重开该派单会话（置 open、广播 `threads.upserted` 并恢复历史任务热内存），与用户侧 `reopenThread` 共用同一重开核心逻辑；覆盖项目内与非项目（系统后台）已关闭派单会话，而用户侧 `reopenThread` 仍只允许活跃项目内会话。所有权限与门禁校验（项目活跃、成员、单跳、熔断、预算）在重开之前完成，任一失败直接返回错误且不改动原会话；已关闭的非派单会话（用户、定时等）传给 `bot_message_send(thread=<id>)` 一律拒绝，Bot 不得擅自重开。

### 5.3 用户侧 RPC

| `method` | `params` | 应答 | 说明 |
| :--- | :--- | :--- | :--- |
| `closeThread` | `threadId` | `{"thread": Thread}` | 现有，语义不变 |
| `reopenThread`（新增） | `threadId: string` | `{"thread": Thread}` | 只允许活跃项目中非默认的 closed 会话；置 open 并广播 `threads.upserted`；对已开放的会话幂等 |
| `listClosedThreads`（新增） | `projectId: string`, `cursor?: string`, `limit?: int` | `{"closedThreads": [Thread], "nextCursor"?: string}` | 按 `(updatedAt desc, id asc)` 分页，`limit` 缺省 30、上限 100，`cursor` 为上一页最后一条的 `id`；排除系统后台话题；活跃、归档中、已归档项目都可查 |

- 快照 `threads` 仍然**只包含开放话题**，语义不变。已关闭话题由项目主页展开「已关闭」时按需分页拉取。
- 在已关闭会话的聊天页发消息时，客户端先调 `reopenThread`，成功后再 `send`；发送路径本身不改。
- Bot 侧 `bot_message_send(thread=<threadId>)` 复用已关闭派单会话时，与 `reopenThread` 共用同一重开核心逻辑（持久化开放状态、广播并恢复任务热内存），同时覆盖项目内与非项目已关闭派单会话；用户侧 `reopenThread` 仍只允许活跃项目内会话。

### 5.4 空闲回收

`engine_reclaim.go` 中「派单会话空闲回收后顺带关闭」以及 `reclaimOrphanDispatchThreadsLocked` 的关闭逻辑，**只对非项目派单会话生效**。项目派单会话空闲时只停终端，保持 open，等负责 Bot 的 `reply`（默认回传即关，显式 `close=false` 时保持开放）或用户关闭。

### 5.5 `board_post` / `board_snapshot`

- `board_post(text: string)`：移除 `card` 参数，只写 `kind=note`。仍然带 `card` 调用时直接拒绝，返回「卡片已停用，事项请用话题承载」，不落盘。
- `board_snapshot()`：输出从 Thread 派生，格式固定如下（纯文本，供 Agent 阅读）：

```text
项目：<项目名>（<projectId>）
开放话题（<N>）：
- [等用户确认] <标题>｜<成员名>｜<threadId>｜<相对时间>
- [工作中] <标题>｜<派单方> → <成员名>｜<threadId>｜<相对时间>｜最近回复：<≤60 字>
- [空闲] …
未读：
#<seq> [<kind>] <发送者>：<正文截断>
```

- 状态取值与排序：`等用户确认`（`threadStatuses = blocked`）> `工作中`（working/running 或有排队任务）> `空闲`；同一状态内按 `lastActiveAt` 倒序。最多 30 行，超出部分写「另有 K 条」。
- 「最近回复」**只出现在派单话题行**，取该话题最近一条任务的 `Reply.Text`。用户话题只给标题和状态，见不变量 5。
- 裁剪：Lead 看到本项目全部开放话题（排除系统后台话题）；成员只看到自己在本项目的开放话题。未读裁剪规则沿用现状。
- 历史 `kind=card` 条目在未读里渲染为 `[note]`，正文优先取 `text`，为空时取 `card.title`。
- `project_list` 原来的「看板卡片统计」改为「开放话题 N / 工作中 W / 等确认 B」。

### 5.6 历史卡片零迁移

- `board.jsonl` 不改写；`kind=card` 条目原样保留在日志里，供人工追溯。
- 重放不再构建卡片投影：`BoardState.Cards` 删除，旧 `board-state.json` 里的 `cards` 字段读入时忽略（缓存本来就可以丢弃）。
- 重放仍然推进 `lastSeq` / 已读水位 / 唤醒预算 / 去重索引，确保预算和已读不被重置。
- 新写入只接受总线类 kind，`card` 不再是合法的写入类型（日志只读兼容）。

### 5.7 归档预检

`projectArchiveBlockersLocked` 删除卡片循环，阻塞项只剩「项目内阻塞中 / 运行中（含排队、`Run != nil`）的话题」。RFC §5.3 的其余归档步骤不变；「绝不删除卡片」改为「绝不删除或改写看板日志」。

### 5.8 托管指令

`adapter/instructions.go` 项目上下文中的看板一行改为：

```text
- 共享看板：<BoardPath>（board_post 记录协作要点，board_snapshot 查看项目开放话题与未读；不要手改）
- 派单会话完成回传后默认自动关闭（仅需保持开放时传 reply(close=false)）；同一事项多轮协作复用原 threadId（已关闭的派单会话会自动重开）；用户会话由用户自己关闭。
- 用户在旧会话里提出与之无关的新事时，建议用户在项目主页新建会话；不要擅自转到别的会话回复。
```

## 6. 信息架构契约

### 6.1 层级（iOS / Mac 一致）

```mermaid
flowchart LR
  L[项目列表 / 侧栏项目图标] --> H[项目主页<br/>= 本项目话题列表]
  H -->|点一行| C[纯聊天页]
  H -->|+ 新建话题| C
  H -->|i| I[项目信息<br/>目录 · 成员 · 邀请 · 归档]
  I -->|成员行「新话题」| C
  C -->|返回| H
```

- **点项目一律进项目主页**，不再直接续聊。删除 `projectLandingThread` / `projectResumeThread` / `lastVisitedThreadByProject`。
- **新建话题的默认对象是 Lead**：用户只需要「开一件新事」，由 Lead 来分派。想直接找某个成员，从「项目信息」里该成员行的「新话题」进入。这样「谁在聊」和「聊哪件事」就解耦了。

### 6.2 项目主页

| 区域 | 内容 |
| :--- | :--- |
| 顶栏 | 项目名；右侧 `+`（新建话题，懒创建，默认 Lead）与 `i`（项目信息） |
| 开放话题 | 平铺本项目全部开放话题（排除系统后台话题和**没有任何消息的空话题**），不按成员分组 |
| 行 | 第一行：成员头像 + 标题 + 时间；第二行：`<成员>：` 或 `<派单方> → <成员>：` 前缀 + 实时状态 / 最新回复摘要（复用 `ConversationPreview.subtitle`）；右侧未读数 |
| 排序 | 等你确认 > 工作中（有排队或运行中任务）> 其余按 `lastActiveAt` 倒序 |
| 行操作 | 左滑：关闭；右滑：重命名（默认话题不可关闭） |
| 已关闭 | 底部折叠分组「已关闭」，展开时才调 `listClosedThreads` 分页；左滑：重新打开 |
| 空态 | 「还没有话题，点右上角 + 开始」 |
| 只读（归档中 / 已归档） | 隐藏 `+` 和滑动操作，顶部显示 `ProjectReadOnlyNotice`，话题都可以只读打开 |

### 6.3 iOS

- 「项目」Tab 列表行不变（`ProjectListRow`），第二行摘要去掉卡片兜底。点击后 push `ProjectHomePage`。
- `ProjectHomePage` 是原生导航页，用 `UIHostingController` 承载共享的 `ProjectHomeView`。右上角两个按钮：`+` 和 `info.circle`；`i` 拉起 `ProjectInfoPage` sheet（名称、目录、Lead、成员列表及每个成员的「新话题」、邀请 / 移除、归档）。
- 聊天页对项目话题和单聊**完全一样**：标题区只显示「话题标题 + 成员」（点击行为与单聊一致），返回键回到项目主页。**删除**项目名胶囊、成员与话题 sheet、进展按钮、项目级 `⋯` 和长按手势。
- 删除：`ProjectProgressPage.swift`、`ProjectMemberTopicsSheet`、`ProjectHeaderCapsuleView`。

### 6.4 Mac

- 主窗口最小宽度 520、侧栏 99，**放不下第三栏**，所以 Mac 采用与 iOS 相同的主区内导航，不加中间列。
- 侧栏 `BotRailView` 结构不变：上方长期 Bot，分隔线下方活跃项目，底部「已归档项目」。项目图标徽标 = 汇总未读 + 忙闲；橙点改为「有等你确认的话题」（从 `threadStatuses` 派生，不再来自卡片）。
- 点项目图标：主区显示共享的 `ProjectHomeView`。顶栏中部是项目名胶囊（点击弹出项目信息 popover），右侧是 `+` 和置顶。
- 点话题行：主区切到聊天页。顶栏左侧 `‹` 返回项目主页，中部复用单聊的 `sessionCapsule`（`BotSessionHeader` + 话题标题），右侧与单聊一致。在聊天页中再点同一个项目图标，也回到项目主页。
- **删除**：`ProjectHeaderCapsule` 顶栏分支、「成员与话题」popover 按钮、`ProjectProgressListView` popover、项目 `⋯` 菜单中的进展项和受阻橙点。
- 独立窗口（弹出的话题）是纯聊天页，没有返回键；⌘K 语义不变。
- 选中模型：`AppState` 新增一种导航目的地「项目主页」（`serverId + projectId`），与现有的 `ConversationRef` 并列。

### 6.5 共享层归属

- `LuluBotClient`：`projectHomeRows(projectId:)`（开放话题行模型：thread、负责 bot、派单方 bot、状态等级、未读、预览）、已关闭分页缓存 `closedThreadsByProject`、`reopenThread` / `listClosedThreads` 调用封装，以及懒创建话题的发送编排。
- `LuluBotDesign`：`ProjectHomeView`、`ProjectThreadRow`，以及改造后的 `ProjectInfoView`（成员行增加「新话题」）。
- Mac / iOS 只负责导航和弹层适配。

## 7. 取舍

- 用户坚持在一条话题里连续聊多件事时，主页只显示一行，状态以最新一件为准。**这是如实反映，不是缺陷**，引导靠主页 `+` 作为最顺手的默认入口。
- 单话题场景下「完成了哪几件事」的历史粒度，退回到对话本身和 git log。真有需要再给 Thread 加「里程碑」，现在不做。
- 用户话题只能由用户自己关闭，开放列表会变长，靠按活跃度排序让旧话题自然沉底。这是 Claude Projects 的取向，换来的好处是 Bot 永远不会替用户把东西藏起来。
- 移除卡片后，Lead 不再有手写的派单清单，改由 `board_snapshot` 从 Thread 派生。代价是「待办但还没派出」的事项没有地方记；真需要时写进 `CONTEXT.md` 或 `board_post` 备注即可。

## 8. 落地分步（每步可独立合入）

| 步骤 | 范围 | 协议 |
| :--- | :--- | :--- |
| Step 1 服务端 | §5 全部（字段、`reply.close`、两个 RPC、回收、`board_*`、归档、指令） | v12 内只做加法；`projectBoards` 暂时保留（冻结，只读） |
| Step 2 双端 UI | §6 全部 | 只用 Step 1 新增的能力 |
| Step 3 收口 | 删除 BoardCard 全部代码、协议字段与测试；`protocol.Version` 升到 13 | 见 `docs/protocol-v13.md` |

各步任务清单与验收标准见 RFC §7.4。

## 9. 修订记录（2026-12-28）

- **不变量 5 从写入端彻底收口**：项目 `board.jsonl` 只承载协作总线事件（`dispatch` / 跨 Bot `reply` / `note` / `subagent` / `feedback` / `system` / 内部 `read` `wake`），不再双写用户普通对话的 `root` 与面向用户的 `reply`；读取端与派生 `board.jsonl` 发布层对存量日志里遗留的 `root` 及无 `TargetBotID` 的 `reply` 一律对所有成员与 Lead 屏蔽（SQLite 原始事件与 `seq` 不变）。
- **项目态势快照独立标签与冷启动触发**：项目话题冷启动投递注入 `<board_snapshot root="…" path="…" pending="…">` 态势快照并推进已读水位，与后续增量 `<board>` 事件流分离；热会话续聊不再按 `lastRead == 0` 重复注入快照。快照正文按转义闭合标签后的真实长度严格控制 `<= 4000` 字符。
- **项目记忆权限挂在命名空间上**：活跃项目所有成员与全局 Lead 均可读写本项目记忆 `project-<id>`；归档中 / 已归档项目对本项目成员与全局 Lead 一律只读；跨项目、非成员与不存在的项目命名空间一律拒绝，`ClearNamespace` 永不触碰 `project-` 前缀。
- **项目看板协调者视角实时取当前项目负责人**：增量过滤与挂起唤醒判定统一使用当前 `project.LeadBotID`，不再使用历史 `state.CoordinatorBotID`；`pending` 仅统计与当前任务同派单树或归属当前任务 / 当前话题的未完成任务、挂起唤醒与未完成子代理。
