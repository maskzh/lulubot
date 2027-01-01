# RFC：单 Bot 多话题并行（Thread）与项目协作（Project & 共享看板）

- 状态：已定稿（用户 2026-12-26 拍板确认）
- 作者：Claude（架构师）｜定稿修订：Lumi
- 范围：P1（Thread）+ P2（Project & 共享看板），P3 只定边界
- 依据：用户 2026-12-26 拍板口径；Luke / Claude 两份前序评审；本仓库 `main` 代码核对
- 术语：代码里叫 `Thread`，界面上叫「话题」（沿用现有「新话题」的叫法）
- 修订：2026-12-27 依据 `docs/adr-thread-as-work-item.md`（**事项 = Thread，移除 BoardCard，看板只做协作总线**）改写 §2.1 / §3.1 / §4.1–4.3 / §4.6 / §5.3 / §6.1 / §6.5 / §7.2，新增 §7.4；与 ADR 冲突处以 ADR 为准

> 术语更新（2026-12-27）：界面「话题」已改称「会话」，「默认话题」改称「主会话」，见 [adr-session-terminology.md](adr-session-terminology.md)；本文正文保留原词。

---

## 1. 背景、目标与非目标

### 1.1 根痛点

当前 **1 个 Bot = 1 条单线程终端会话**：`protocol.Bot` 同时持有人设（`Name` / `Summary` / 工作区指令）、执行上下文（`HerdrSessionName` / `SessionID` / `HasConversation`）和会话主键（`DispatchTask.ConversationID()` 单聊直接返回 `BotID`）。结果是：

- 同一个角色只能串行：第二件事要么排队，要么被合并进正在跑的任务的 `FollowUps`（`engine_dispatch.go` 按 Bot 找运行中任务）。
- 不相关的事挤进同一上下文，串线、上下文膨胀。
- 「项目」「临时角色」「协作板」只能分别外挂（`subagent_*`、按根任务的 `board.jsonl`），概念越来越多。

### 1.2 目标

1. **一个 Bot 能同时推进多件不相关的事**，彼此上下文隔离，可分别追问、停止、恢复。
2. **Bot 统一承载两种角色形态**：长期角色（跨项目常驻）和项目角色（随项目创建、随项目归档结束）。
3. **项目作为长期上下文容器**：目录、项目指令、共享看板；多角色在里面按星型主干 + 单跳用户直派拓扑协作。
4. **概念与心智足够轻量**：三个一等概念 + 一个附属数据结构，复用现有聊天页与运行时，不长出平行 UI。

### 1.3 非目标

- 不做群聊或任何多方共享对话记录（`GroupChat` 已弃用，不复活）。
- 不做依赖图、自动排期、拖拽看板、跨服务器项目。
- 内核不管理 git / worktree / 代理 / Rex：这些继续由 Skill（worktrunk、yzsc）负责，内核只认目录。
- P1/P2 不删除 `subagent_*`（降级保留，P3 再评估）。
- 不做 Lumi 自动识别并路由到项目（P3 以后视需要）。

---

## 2. 核心概念与数据模型

### 2.1 三轴模型

| 轴 | 概念 | 回答 | 持有 |
| :--- | :--- | :--- | :--- |
| 谁 | **Bot** | 我是谁、记得什么 | 人设、头像、默认引擎/模型、工具权限、记忆命名空间、可选 `projectId` |
| 做什么 | **Thread** | 我此刻在做哪件事 | 外部会话 ID、运行目录、目标目录、标题、运行代次 |
| 在哪 | **Project** | 这件事属于哪个长期上下文 | 目录引用、lead、成员引用、共享看板 |

附属数据结构 **Board**：每个 Project 一份，`board.jsonl` 是唯一写日志，**只做协作总线**（派单、回传、唤醒、预算、熔断、已读、备注），不包含任何可变的投影实体。

**事项 = Thread**：用户要办的「一件事」只有一个归属，就是一条 Thread。它的状态只来自持久化的 `Thread.Status`（open / closed）和运行时的 `threadStatuses` / 排队任务，任何 Agent 都不手工维护进度（见 ADR）。

```mermaid
erDiagram
  BOT ||--o{ THREAD : "并行执行（同话题串行，跨话题并行）"
  PROJECT ||--o{ BOT : "项目角色（生命周期绑定）"
  PROJECT }o--o{ BOT : "受邀长期角色（引用）"
  PROJECT ||--o{ THREAD : "作用域"
  PROJECT ||--|| BOARD : "一块看板（协作总线）"
```

**硬规则**：任何对话记录只有两方——用户 ↔ 某个 Bot 的一条 Thread。Bot 之间只通过看板与结构化派单协作，从不共享对话记录。这是本设计不重蹈 `GroupChat` 的结构性保证。

### 2.2 Bot（瘦身）

```go
type Bot struct {
    ID, Name, AgentID          string
    WorkspacePath              string   // Bot 家目录：人设指令、头像、topics/ 归档；不再是唯一 cwd
    MemoryNamespace            string
    EnabledMCPs, EnabledSkills []string
    Summary, Avatar            *string
    IsLead, IsPinned           bool     // IsLead = 全局 Lead Bot（现有语义，与项目 lead 无关）
    HotKey                     *HotKeyCombo
    IMChannels                 []IMChannelConfig
    DisabledToolGroups         []string
    ScheduleAgentID            *string
    Model, Effort              *string
    CreatedAt                  Timestamp
    ProjectID                  *string  // 新增（P2）：为空 = 长期角色；有值 = 项目角色
    // 移除：HerdrSessionName / SessionID / HasConversation → 迁入 Thread
}
```

- 长期角色与项目角色**同一个结构**，只差 `ProjectID`。项目角色能力与长期角色相同：可直接聊天、开多条话题、接受派单。
- 项目角色不进全局侧栏，只在所属项目下出现；项目归档时停服（见 §5）。
- 从长期角色「以模板创建」项目角色：只复制人设文本与默认引擎配置（快照），不复制记忆、历史、IM 绑定、凭据、Lead 权限。

### 2.3 Thread

```go
type Thread struct {
    ID          string     // 默认话题沿用 botId（迁移零改键，见 §6.3）
    BotID       string
    ProjectID   *string    // P2；为空 = 不属于任何项目
    Title       string
    Kind        string     // "default" | "user" | "dispatch" | "schedule"
    Status      string     // "open" | "closed"；运行态（离线/工作/空闲/阻塞）由运行时实时计算，不落盘
    RunDir      string     // 托管运行目录，见 §3.3
    TargetDir   *string    // 可选：授权目标目录（代码仓库 / yzsc 工作区）
    LaunchMode  string     // "hosted" | "direct"，见 §3.3
    AgentID     string     // 创建时从 Bot 固化；Bot 换引擎不影响已有话题
    Session     ThreadSession
    Generation  int        // 单调递增运行代次，持久化在 Thread 上（清空 Run 后不重置），用于拒绝旧进程迟到回调
    Run         *ThreadRun // 当前执行意图，见 §3.6
    ScheduleID  *string    // Kind=schedule 时
    CreatedAt, UpdatedAt, LastActiveAt Timestamp
}

type ThreadSession struct {
    Integration string // claude-code | codex | agy | pi
    ExternalID  string // 引擎侧真实会话 ID；空 = 尚未绑定
    State       string // "none" | "pending" | "bound"
}

type ThreadRun struct {
    Generation   int    // 本次启动绑定的代次（取自 Thread.Generation 递增后的值）
    TerminalName string // 满足 herdr ≤ 32 字符上限的短且唯一终端名（如 th-<8位短键>-g<gen>），通过持久化绑定表映射到完整 (threadId, generation)
    State        string // "starting" | "running" | "stopping"
    StartedAt    Timestamp
}
```

- **默认话题**：每个 Bot 恰好一条 `Kind=default`、不可关闭，对应现在的「主会话」。IM 渠道和主会话定时任务默认投递到这里。
- **新话题**：现有「新话题 / 重置上下文」（轮换 `bot.sessionId`）语义改为「开一条新 Thread」，旧话题保留可找回；默认话题的重置仍是轮换其会话（`Session` 清空）。
- **独立定时任务会话**：迁为 `Kind=schedule` 的 Thread；现有「每任务一条会话、跑满 `sessionRotateRuns` 轮换」改为「关闭旧 Thread、开新 Thread」。
- **派单会话回传即关与复用**：`Kind=dispatch` 的派单会话在 `reply` 回传完成后默认自动关闭（仅显式 `close=false` 保持开放），非项目派单会话在空闲回收停止终端成功后仍顺带置为 `closed` 并广播移除（回收已天然校验无未完成任务、无子代理、无待触发定时任务且空闲满时限）；同一事项多轮协作由发起方用 `bot_message_send(thread=<threadId>)` 复用原会话，已关闭的派单会话会自动重开（先完成全部权限与门禁校验，任一失败不重开）；已关闭的用户、定时等非派单会话不允许 Bot 重开，历史记录保留可查，运行目录由回收机制清理。
- 同一条 Thread 内串行；不同 Thread 并行（§3.5 暂不提供并发上限）。

### 2.4 Project（P2）

```go
type Project struct {
    ID           string
    Name         string
    Dir          *string   // 项目目录引用（如 ~/Workspaces/yzsc/prj0099455）；为空则用 ~/.lulubot/projects/<id>/docs/
    LeadBotID    string    // 必填；可为项目角色，默认创建者（长期角色）
    MemberBotIDs []string  // 只存受邀的长期角色；项目角色按 Bot.ProjectID 反查，不重复维护
    Status       string    // "active" | "archiving" | "archived"
    CreatedAt    Timestamp
    ArchivedAt   *Timestamp
}
```

- 没有 `Paused`：暂停就是不说话。`archiving` 只是归档流程中的中间态（禁止新派单），不暴露为用户可选状态。
- `Dir` 只是引用：LuluBot **不向其写入任何文件、不删除、不改名**（见 §5.2）。

### 2.5 存储布局

```text
~/.lulubot/
├─ state/
│  ├─ bots.json                 # Bot（瘦身后）
│  ├─ threads.json              # 新增：全部 Thread 元数据（原子替换写）
│  ├─ projects.json             # P2 新增
│  ├─ tasks.json                # 现有；DispatchTask 新增 threadId，按 threadId 归组
│  ├─ read-cursors.json         # 键从 conversationId(botId) → threadId（默认话题同值，零迁移）
│  └─ schema.json               # 新增：数据 schema 版本，驱动一次性迁移
├─ bots/<bot-dir>/              # Bot 家目录（人设 AGENTS.md 托管块、topics/、头像）
│                               # 同时作为该 Bot 默认话题的 RunDir（迁移零搬家）
├─ threads/<thread-id>/         # 非默认话题的托管运行目录
│  ├─ AGENTS.md                 # 三层指令合成产物（只读生成物）
│  ├─ CLAUDE.md -> AGENTS.md
│  ├─ .mcp.json / .agents/ / .pi/ / .codex/   # 各引擎配置（按需生成）
│  ├─ target -> <TargetDir>     # hosted 模式下指向授权目标目录的软链
│  └─ sessions/                 # pi --session-dir 等引擎私有会话目录
├─ projects/<project-id>/       # P2
│  ├─ board.jsonl               # 唯一写日志
│  ├─ board-state.json          # 派生状态（可由 board.jsonl 完整重建）
│  ├─ docs/                     # 无 Dir 的项目在这里放 AGENTS.md / CONTEXT.md
│  └─ files/                    # 多 Bot 共享资料、评审报告、截图与大文件产物（硬红线：严禁放可写的状态或进度文件）
└─ bots/shared/<rootTaskId>/    # 非项目协作看板：与项目看板同一引擎，按根任务键寻址
```

---

## 3. 指令分层、记忆分层与引擎运行时

### 3.1 指令三层

| 层 | 来源 | 内容 | 注入方式 |
| :--- | :--- | :--- | :--- |
| 角色层 | Bot 家目录 `AGENTS.md`（人设 + LuluBot 托管约定，`BotInstructions.defaultTemplate` 渲染） | 我是谁、长期规则 | 合成进运行目录 / 启动参数 |
| 项目层 | `Project` 元数据 + `Dir` 引用 | 项目名、lead、成员、目录位置；**指向**项目目录的 `AGENTS.md` / `CONTEXT.md`，要求开工先读 | **只注入引用，不复制内容**，避免过期副本 |
| 任务层 | 话题首条消息（含派单正文） | 这条话题要做什么、验收标准 | 正常消息投递 |

项目层只放引用的理由：yzsc 工作区的 `AGENTS.md` 由 `workspace.json` 渲染、`CONTEXT.md` 持续回写，复制一份必然漂移；direct 模式下引擎还会原生加载目标目录的指令文件，复制会造成重复。

### 3.2 记忆分层

| 场景 | 召回命名空间 | 写入去向 |
| :--- | :--- | :--- |
| 长期角色，不在项目内 | `bot.memoryNamespace` | 自己的记忆 |
| 长期角色，在项目内 | `bot.memoryNamespace` + `project-<id>` | 个人经验写自己；项目事实写项目文档或 `project-<id>` |
| 项目角色 | `project-<id>`（+ 自己的 `project-<id>/<botId>`） | 同上 |
| 归档 | — | lead 显式提炼可复用经验到自己的记忆或报告给全局 Lead 写共享记忆；**禁止自动把项目内容写入全局** |

`MemoryBootHook` 已按命名空间执行 `ai-memory boot --namespace`，扩展为可传多个命名空间即可。

### 3.3 Thread 托管运行目录（4 引擎统一方案）

**约束**：外部目录（代码仓库、yzsc 工作区）绝不写入 LuluBot 生成的任何文件（现有 `ExternalAgent.subagentLaunchCommand` 铁律的推广）。

两种启动模式，按「引擎能力 × 是否有目标目录」自动选择，用户无感：

| 模式 | cwd | 指令 / MCP / Hooks 来源 | 适用 |
| :--- | :--- | :--- | :--- |
| **hosted**（基线，4 引擎通用） | `RunDir` | 全部生成在 `RunDir`；目标目录以 `RunDir/target` 软链 + 引擎授权参数挂载为授权目录（Claude Code 走 `settings.local.json` 的 `permissions`，不用 `--add-dir`） | 无目标目录的话题（全部引擎）；有目标目录但引擎不能参数化注入（agy；pi 的 MCP） |
| **direct**（能力门控优化） | `TargetDir` | 指令走 `--append-system-prompt-file RunDir/AGENTS.md`；MCP 走 `--mcp-config RunDir/.mcp.json`；会话文件放 `RunDir`；零文件写入 cwd | 有目标目录且引擎全参数注入：claude-code；codex（见下） |

direct 的价值：引擎在真实仓库根启动，git 根识别、仓库自身 `AGENTS.md` / `CLAUDE.md` 原生加载、相对路径工具都正常；hosted 下这些要靠 Agent 自己 `cd target`。

**4 引擎能力矩阵（依据本机实测）**：

| 引擎 | 指令注入 | MCP | Hooks | 会话 ID | 恢复 | 模式 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| claude-code | `--append-system-prompt-file` | `--mcp-config` | `--settings` | **预分配** `--session-id <uuid>` | `--resume <uuid>` | direct / hosted |
| pi | `--append-system-prompt <file>` | 仅 cwd `.pi/mcp.json` | — | **预分配** `--session-id` + `--session-dir RunDir/sessions` | `--session <id>` | hosted（MCP 限制）；若 pi 支持指定 MCP 路径再切 direct |
| codex | `-c developer_instructions=...` | `-c mcp_servers...`（现有） | 目前写 cwd `.codex/hooks.json` | Hook 回写 | `codex resume <id>` | P1 先 hosted；验证 `CODEX_HOME` 指向 `RunDir/.codex` 可承载 hooks 后切 direct |
| agy | 仅 cwd `.agents/` | 仅 cwd `.agents/` | 仅 cwd `.agents/` | Hook 回写 | `--conversation <id>` | **仅 hosted** |

`LaunchMode` 在 Thread 创建时决定并固化；引擎能力变化只影响新话题。

### 3.4 精确会话恢复（移除「恢复最近一次」）

现状 `adapter/provisioner.go:300-336`：Codex 无记录时用 `--last`、AGY 用 `--continue`。在多话题下，同一 cwd / 同一引擎的「最近一次会话」可能属于别的话题，**会串线**。规则改为：

1. claude-code / pi：首次启动前预分配会话 ID 写入 `Thread.Session`（`State=bound`），之后永远按该 ID 恢复。
2. codex / agy：首次启动 `State=pending`；Hook 回报真实 ID 后经 `(terminalName → threadId, generation)` 校验写入，置 `bound`。
3. 任何引擎在 `State != bound` 时需要重启：**冷启动新会话**，并在首条消息前注入本话题最近若干轮问答原文（server 持有完整 transcript，按字数预算截取，不需要额外摘要文件）。
4. 删除常量 `codexResumeLastFlag` / `agyResumeContinueFlag` 及 `ResumingTemplate` 中把 `--conversation` 换成 `--continue` 的分支。

### 3.5 并发策略与目录占用

| 限制 | 默认值 | 超限行为 |
| :--- | :--- | :--- |
| 同一 Thread | 1 个执行 | 新消息：运行中则作为追问合并；否则排队 |
| 每 Bot 活跃 Thread（有终端在跑） | **暂不提供**（不做限制） | — |
| 每服务器活跃终端 | **暂不提供**（不做限制） | — |

*(用户拍板：并发上限配置暂不提供，默认不做硬限制，遇到真实内存/配额瓶颈后再评估；同 Thread 仍严格保持单执行串行。)*

目录占用：P1 不加锁。两个活跃话题解析到同一 `TargetDir` 真实路径且都可能写入时，server 在后到的话题里插入一条系统提示，建议改用独立 worktree（由 worktrunk / yzsc 创建，再把 worktree 路径作为新话题的目标目录）。是否升级为强制互斥，看 P1 实际使用再定。

### 3.6 执行意图持久化与崩溃对账

现状问题（已核对）：
- `engine_mcp_subagents.go` 先启动终端再登记、先注销再停止，崩溃窗口里会留下无人认领的终端。
- `runtime/herdr.go:590-593` `StopTerminal` 吞掉 `hc kill` / `hc rm` 错误，调用方无法判断是否真的停掉。

规则：
1. **先写意图再动进程**：启动前将 `Thread.Generation` 单调递增并持久写入，同时写入 `Thread.Run = {Generation, TerminalName, State: starting}`（原子写入 `threads.json`，其中 `TerminalName` 为校验唯一且 ≤ 32 字符的短名以符合 `runtime/herdr.go:70-71` herdr 上限），再 `hc` 启动；成功后置 `running`。停止前置 `stopping`，确认终端消失后仅清空 `Run`（**保留 `Thread.Generation` 绝不归零**）。
2. `StopTerminal` 返回 `error`；`kill` 失败时以 `hc ls` 复核，仍存在则保留 `stopping` 并由回收循环重试。
3. **启动对账**（`BotEngine.start()` 与事件流重连时，与现有 `refreshBotStates()` 一起）：
   - 终端存在、Thread `Run` 为 `starting/running` 且代次匹配 → 恢复跟随。
   - Thread `Run` 为 `stopping` 且终端仍存在 → **继续执行停止并复核消失**，完成后清空 `Run`。
   - Thread 记录 `starting/running/stopping`、终端不存在 → 清空 `Run`，话题回到离线（下次投递按 §3.4 恢复）。
   - 终端名属于新短命名空间（如 `th-` 前缀）但绑定表无匹配 / Thread 已关闭 / 代次落后 → 停掉。
   - 无法判定归属的终端 → 保留并在日志与 Lead Bot 通知中报告，不擅自删除。
4. **代次校验**：Hook、MCP 调用（已带 `sessionKey`，`engine_mcp.go`）、`reply`、阻塞卡片回调都先按终端名解析 `(threadId, generation)`；代次不是当前代次的一律丢弃（只记日志）。`engine_hooks.go` 中「非主会话直接 return」的过滤改为按绑定表分派到对应 Thread。

### 3.7 空闲回收

`IdleReclaim` 从「每 Bot 主会话 + 独立定时会话」推广到「每个 Thread」：空闲满 60 分钟且无进行中任务、无待触发定时任务时结束终端，保留 `Session` 以便恢复；`Status=closed` 的话题立即回收。回收只动进程，不动话题。

---

## 4. 共享看板、星型主干 + 单跳用户直派协作与 MCP 工具

### 4.1 看板事件 schema（`projects/<id>/board.jsonl` 与 `bots/shared/<root>/board.jsonl` 共用 `store.BoardEntry`）

单一 `store.BoardEntry` 类型按看板键寻址，项目看板落盘 `projects/<id>/`，非项目协作落盘 `bots/shared/<root>/`：

```json
{
  "seq": 42,
  "ts": "2026-12-26T09:30:00Z",
  "kind": "root | dispatch | reply | note | card | feedback | subagent | read | wake | system",
  "turnId": "u-20261226-093000-ab12",
  "fromBotId": "…", "fromName": "Lumi", "fromThreadId": "…",
  "targetBotId": "…", "targetName": "Claude", "targetThreadId": "…",
  "mentions": ["Claude"],
  "taskId": "…", "parentTaskId": "…",
  "text": "…（单条上限沿用 maxBoardEntryRunes 注入截断；落盘不截断但建议 ≤ 2000 字，大内容传路径）",
  "card": {"id": "c-7", "rev": 3, "title": "…", "status": "todo|doing|blocked|done",
           "ownerBotId": "…", "threadId": "…", "result": "…", "artifacts": ["/abs/path"]},
  "depth": 1,
  "readSeq": 42,
  "dedupKey": "…"
}
```

- `turnId`：每次**用户发言**生成一个，由该发言引发的派单、回复、唤醒全部继承，用于预算（§4.3）。
- `kind=card`：**已停用**（ADR）。新写入不再接受；历史条目只读兼容，重放时不投影，只推进 `lastSeq` / 已读 / 预算 / 去重。
- `kind=read` / `kind=wake`：可去重记录各话题的**已读水位推进**（`readSeq`）与**实际唤醒扣次**（归属 `turnId`），确保删除 `board-state.json` 后仅靠重放 `board.jsonl` 即可精确恢复已读状态与预算计数，不重复唤醒、不重置预算。
- 日志唯一真源：首次访问看板时在 store 锁内按 `board.jsonl` 顺序重放构建内存投影，追加成功即推进内存 `lastSeq`；`board-state.json` 仅是可丢弃缓存（保留旧协作板元数据），冷启动不盲信落后于日志的旧投影。读取出错或中间行损坏报错并中止追加，仅容忍并截断末尾无换行的半行。

### 4.2 看板投影规则（卡片已移除）

server 是唯一写者，在追加前校验。投影只包含 `lastSeq` + 各话题已读水位 + 按 `(boardKey, turnId)` 的派单与唤醒预算 + 熔断标记 + 去重索引，全部由 `board.jsonl` 重放得到；`board-state.json` 只是可丢弃的缓存。

1. 原卡片投影与写前校验（`rev`、负责人、改派）**整体移除**，事项状态由 Thread 承载（ADR §3）。
2. 旧缓存里的 `cards` 字段读取时忽略；`board.jsonl` 永不改写。
3. 砍掉 `tasks.json` 式的独立可写任务文件；`CONTEXT.md` 只放已拍板的决策与契约，且只由 lead 写（单写者）。进度一律看 Thread。

### 4.3 星型主干 + 单跳用户直派与护栏

| 护栏 | 规则（server 强制，不靠提示词） |
| :--- | :--- |
| 星型主干 + 单跳用户直派 | 项目内派单允许：用户 → 任意成员；lead → 任意成员；成员 → lead；成员 → 自己。用户直接发起的任务（`parent.FromBotID == nil`）中，成员可直接向同项目其他成员单跳派单；他人派单任务里的二次转派仍禁止，被拒提示点名上游派单方与项目负责人（无上游上下文时只提示项目负责人）。正文里的 `@名字` 只是文本，不触发唤醒 |
| 回合预算 | 按 `(projectId, turnId)` 计：接力深度 ≤ 4、自动唤醒 ≤ 12（沿用现有常量）；同回合派单次数与自动唤醒次数共用 `turnId` 预算上限，超限即熔断交 lead 收口；**用户每次发言重置** |
| 计数口径 | **所有**自动唤醒都计数，包括异步 subagent 汇报。修复 `engine_subagent_board.go:370-380` 传 `countWake=false` 导致子代理汇报可无限唤醒父 Bot 的漏洞 |
| 熔断 | 超限即熔断：停止自动唤醒与继续派单，系统条目上板，lead 收到一次通知，向用户呈现一张可接管的阻塞卡片（`render` blocking） |
| 注入预算 | 沿用 `maxBoardEnvelopeEntries=10` / `maxBoardEnvelopeRunes=4000` / `maxBoardEntryRunes=600`；`board_snapshot` 按读者裁剪：成员只得自己的开放话题 + 与自己相关的未读；lead 得本项目全部开放话题的一行摘要 + 未读（用户话题只有标题与状态，见 ADR §5.5） |
| 触发执行 | 只有明确派单与用户消息会启动执行；浏览看板、改标题、被正文提及都不触发 |

### 4.4 派单的纠偏与取消

前序协作中观察到：发起方连续追补纠偏时，Bot 发起的派单永远不会并入目标正在跑的任务（`engine_dispatch.go` 合并条件要求 `FromBotID == nil`），只能另起排队任务，造成「排队裂变」。规则：

1. `bot_message_send` 返回 `{taskId, threadId}`，发起方后续纠偏显式带上 `thread=<threadId>`。
2. 同一发起方、同一 `turnId` 的消息投到同一话题时：
   - 目标任务**排队中** → 并入该排队任务（追加到其正文），不新建任务。
   - 目标任务**运行中** → 作为追问（FollowUp）投递，与用户追问同一路径。
3. 取消：新增 `bot_message_cancel(task_id, reason?)`，只有发起方或用户可调用。排队中 → 直接移除；运行中 → 中断该话题当前执行（只中断这一个话题）并标记取消；均写一条 `system` 条目上板，并照常回传发起方。
4. 不同话题的消息永不合并。

### 4.5 非项目协作（原隐式项目，P2 已取消）

- 全系统只保留一套看板引擎，按 `boardKey` 寻址：显式项目用 `ProjectID` 落盘 `projects/<id>/`，非项目协作沿用 `RootTaskID` 落盘 `bots/shared/<root>/`。
- 不再创建隐式 `Project` 记录，不镜像双写；非项目协作的协调者/接力/预算/注入仍由既有根任务看板承载，看板键缺省为根任务 ID。
- 显式项目在同一引擎上只增加 `board_post` / `board_snapshot` 工具、星型主干 + 单跳用户直派与成员授权校验（卡片已按 ADR 移除）。

### 4.6 MCP 工具规约

| 工具 | 参数 | 说明 | 阶段 |
| :--- | :--- | :--- | :--- |
| `bot_message_send` | `to`, `text`, `task_id?`, `thread?: "new" \| <threadId>` | 给 Bot 派单，**可发给自己**以开并行会话；默认 `new`；传已有 `threadId` 复用同一事项的多轮协作（已关闭的派单会话会自动重开，非派单会话拒绝）；返回 `{taskId, threadId}`；项目内受星型主干 + 单跳用户直派约束 | P1 |
| `bot_message_cancel` | `task_id`, `reason?` | 取消自己发起的派单 | P1 |
| `bot_create` | `name`, `persona`, `agent`, `project?`, `template_bot?` | 带 `project` 建项目角色（仅该项目 lead 可调用） | P2 |
| `board_post` | `text` | 唯一写板工具，只写 `note`（`card` 参数已移除，ADR） | P2 |
| `board_snapshot` | — | 唯一读板工具，输出从 Thread 派生的开放话题 + 未读，按调用者裁剪（ADR §5.5） | P2 |
| `reply` | 新增 `close?` | 三态：缺省时派单会话满足四条件即自动关闭（回传即关）；`close=false` 保持开放；`close=true` 显式关闭，不满足条件时提示已忽略；用户发起的任务不能被 Bot 关闭（ADR §5.2） | ADR Step 1 |
| `subagent_*` | 不变 | 降级为内部一次性执行工具，见 §4.7 | 保留 |

不新增 `project_role_*`、`board_task_upsert` 等平行工具。项目的创建、归档、成员邀请走客户端 UI 与 CLI（`lulubot project …`），P2 不开放为 MCP 工具，避免 Bot 自行开项目。

### 4.7 与降级 `subagent` 的共存边界

| | Thread（Bot 的话题） | subagent |
| :--- | :--- | :--- |
| 身份 | 有（属于某个 Bot） | 无 |
| 用户可见、可直接聊 | 是 | 否（只在父话题的过程里出现） |
| 可被派单、跨轮负责 | 是 | 否 |
| 用途 | 一切「要有人负责」的工作 | 一次性编译、并行搜索、跑脚本 |

- subagent 归属改为**父话题**（记录 `parentThreadId`），其汇报唤醒父话题而不是 Bot，并计入唤醒预算。
- 不把存量 subagent 迁成角色；P3 再评估是否改由「给自己开话题」完全吸收。

---

## 5. 项目生命周期、外部目录与归档

### 5.1 创建

用户在客户端新建项目：名称、可选目录（如 yzsc 工作区）、lead（默认当前长期角色）。lead 可在项目内用 `bot_create(project=…)` 建项目角色，用户可邀请已有长期角色加入（写入 `MemberBotIDs`）。

### 5.2 外部目录挂载（含 yzsc）

- `Project.Dir` 与 `Thread.TargetDir` 只是**授权引用**：LuluBot 不在其中写文件、不删除、不移动。
- 目录合法性按服务器真实路径（`filepath.EvalSymlinks`）校验并记录；软链与 cwd 都不是沙箱，不作为安全边界宣传。
- yzsc：`Dir` 指向 `~/Workspaces/yzsc/<prj>/`（非 Git 仓库）。项目层指令引用其 `AGENTS.md` / `CONTEXT.md`；具体改代码的话题 `TargetDir` 指向其中某个子仓 worktree。yzsc 的 `workspace.json`、`CONTEXT.md` 回写约定、`yzsc status` / `check-clean` 全部照旧，由 Skill 驱动。

### 5.3 归档（只作用于项目边界）

1. 置 `archiving`：拒绝新派单、清掉延迟唤醒。
2. 列出阻塞项供用户确认：运行中（含排队、`Run != nil`）/ 阻塞中的项目话题；外部只读预检（如 `yzsc check-clean`）等真实接入时再加。
3. 停止**属于本项目的话题**（`Thread.ProjectID == 本项目`）：统一取消存量任务并复用 `stopThreadRun` 停终端，不关闭话题；归档后全部成员话题保留开放只读可查，写入与新建由 `Project.Status` 经唯一 `threadServiceErrLocked` 冻结（空闲回收不关闭只读话题）；失败可重试，启动对账续做 `archiving`。
4. 项目角色：停服（禁止投递、撤销 MCP 工具权限），保留 Bot 记录用于署名与历史只读展示；只清理非默认话题 `RunDir` 中可再生的托管配置/软链，绝不递归删除目录，保留 `history.jsonl` 与用户文件。
5. 冻结看板（拒绝追加），置 `archived`，移出侧栏；重复归档幂等返回且不改写 `ArchivedAt`。

**绝不**：删除 / 修改 `Dir` 与任何 worktree；停止长期角色在其他项目或私聊中的话题；删除或改写看板日志与对话记录。

---

## 6. Protocol v12、存量迁移与双端最小 UI

### 6.1 协议边界

- `EngineProtocol.version` 11 → 12。server 握手现为**严格相等**校验（`docs/protocol-v11.md`：不一致返回 `protocol_mismatch` 并断开），v12 维持严格校验，**不做 v11 兼容层**：
  - 理由：Swift 端遇到未知事件名直接返回 nil 静默忽略（`Sources/LuluBotKit/EngineEvent+Codable.swift:430-435`），v11 客户端连上 v12 server 会把多话题的事件悄悄丢掉或错归到 Bot，不可靠；双版本过滤的维护成本也与「轻量」相悖。
  - Mac App 内置 server，同版本升级；iOS 与远程 Linux server 需同步发版。`protocol_mismatch` 的错误信息里带上「请升级客户端 / server」的明确文案。
- 主要变更：
  - 新模型 `Thread`；快照新增 `threads`；新事件 `threads`（增量）。
  - `DispatchTask` 新增必填 `threadId`；`ConversationID()` 返回 `threadId`。
  - 客户端 `ConversationRef.conversationId` 语义由 botId 变为 threadId（复合键 `serverId|threadId` 结构不变）。
  - 新请求：`createThread(botId, title?, targetDir?)`、`closeThread`、`renameThread`；`send` / 追问 / 取消 / 已读 / 卡片回调 / 历史分页全部按 `threadId` 寻址，`botId` 只作作者与配置引用。
  - `Bot` 移除 `herdrSessionName` / `sessionId` / `hasConversation`。
  - P2：`projects` 快照与事件；不向客户端推送 `board.jsonl` 条目流。原看板派生摘要 `projectBoards` 已冻结，v13 移除；已关闭话题经 `listClosedThreads` 按需分页，重新打开用 `reopenThread`（见 `docs/protocol-v13.md`）。

### 6.2 群聊的处理（已拍板彻底清理）

群聊已弃用，v12 **彻底移除群聊的协议面、服务端业务编排与双端 UI**（`createGroup`、群事件、`GroupSessionHeader` / `GroupSpeakerHeader` / `GroupTypingRow` / `GroupDraft`、`server/internal/group/` 相关运行态等），仅保留磁盘历史数据目录不删，避免为弃用功能适配 Thread 寻址。

### 6.3 存量数据迁移（server 启动时一次性执行）

1. 读 `state/schema.json`；版本低于目标则先把 `state/` 整体备份为 `state.bak-<时间戳>/`。
2. 每个 Bot 生成默认话题：`Thread.ID = bot.id`（**会话键不变**，`tasks.json` 里的单聊任务、`read-cursors.json`、`surfaces.json`、`topics/` 全部无需改写）；`RunDir = bot.WorkspacePath`；`Session` 取自 `bot.sessionId` / `hasConversation` / `agent-sessions.json`（以 Hook 记录的真实 ID 为准；Codex / AGY 没有记录则置 `none`，下次冷启动 + 注入最近问答，不再 `--last` / `--continue`）。
3. 所有单聊 `DispatchTask` 补 `threadId = botId`。
4. 独立定时任务会话（终端名含 `-sched-`）迁为 `Kind=schedule` 的话题，`schedules.json` 中的会话引用改为 `threadId`。
5. 现有终端按旧名继续跟随到自然结束；新启动一律使用校验唯一且 ≤ 32 字符的短终端名（如 `th-<8位短键>-g<gen>`，严禁直接拼接 36 位 UUID 超过 herdr 32 字符上限），并通过持久化绑定表映射完整 `(threadId, generation)`。`PruneOrphanedState` 同步识别新旧两种命名，避免重启误删活跃映射。
6. 写入新 `schema.json`。迁移幂等：重复执行不产生重复话题。

### 6.4 双端最小 UI（P1）

- **不新增会话类型、不新增页面**：每条话题就是一次普通单聊，复用现有聊天页、`BotConversationModel`、`ConversationMountPool`（LRU 键改为 `serverId|threadId`）。
- **Mac**：侧栏仍按 Bot 一行；Bot 有多条打开的话题时可展开显示（默认话题置顶，其余按最近活跃）。聊天页顶部 `BotSessionHeader` 增加话题切换菜单与「新话题」按钮。
- **iOS**：会话列表一行一个 Bot；进入后顶部标题可点开话题列表切换；会话详情页的「新话题」改为新建话题。
- 话题选择器与话题列表逻辑放 `LuluBotClient`（索引、排序）与 `LuluBotDesign`（共享组件），Mac / iOS 只做导航适配。
- Bot 头像上的忙闲徽标改为「任一话题工作中」的汇总，不再作为并发锁。

### 6.5 双端最小 UI（P2，2026-12-27 按 ADR 重写）

信息架构以 `docs/adr-thread-as-work-item.md` §6 为唯一契约，这里只列要点：

- **层级**：项目列表（iOS「项目」Tab / Mac 侧栏项目图标）→ **项目主页 = 本项目话题列表** → 纯聊天页。点项目一律进主页，不再直接续聊。
- **项目主页**：顶栏是项目名、`+`（新建话题，懒创建，默认交给 Lead）和 `i`（项目信息）。开放话题平铺，不按成员分组，排序为等你确认 > 工作中 > 最近活跃；底部折叠「已关闭」，按需分页；左滑关闭 / 重新打开，右滑重命名。
- **聊天页**：项目话题和单聊完全一样，标题区只显示「话题标题 + 成员」，返回到项目主页。去掉项目名胶囊、成员与话题浮层、进展胶囊 / 页面、项目级 `⋯` 和长按手势。
- **项目信息**：目录、Lead、成员（每个成员行带「新话题」，这是直接找某个成员的入口）、邀请 / 移除、归档预检与确认。
- **Mac**：主窗口最小宽度放不下第三栏，所以采用主区内导航，与 iOS 同构；侧栏结构不变，项目图标的橙点改为「有等你确认的话题」。
- **归档中 / 已归档**：项目主页和聊天页只读（`ProjectReadOnlyNotice`），隐藏 `+`、输入框和滑动操作，话题都可以只读打开。
- **共享层**：行模型、排序、已关闭分页与懒创建编排放在 `LuluBotClient`；`ProjectHomeView` / `ProjectThreadRow` / `ProjectInfoView` 放在 `LuluBotDesign`；两端只负责导航适配。

---

## 7. 分期实施路线

### 7.0 P0：可先行合入的独立修复（不依赖新模型）

| # | 改动 | 位置 | 验收 |
| :--- | :--- | :--- | :--- |
| 0.1 | subagent 汇报计入唤醒预算（去掉 `countWake=false` 特例） | `engine/engine_subagent_board.go:370-380` | 新测试：子代理连续汇报超过上限时触发熔断 |
| 0.2 | `StopTerminal` 返回错误并复核 | `runtime/herdr.go:590-593` 及调用方 | 新测试：kill 失败时调用方拿到错误，回收循环重试 |
| 0.3 | 删除 `--last` / `--continue` 回退，无记录则冷启动 + 注入最近问答 | `adapter/provisioner.go:300-336, 388-411` | 新测试：Codex / AGY 无会话记录时生成的命令不含这两个参数 |
| 0.4 | subagent 先登记后启动、先停止后注销 | `engine/engine_mcp_subagents.go` | 新测试：启动中途失败不留未登记终端 |

### 7.1 P1：单 Bot 多话题并行（可编码颗粒度）

| # | 工作项 | 主要改动 |
| :--- | :--- | :--- |
| 1.1 | Thread 模型与存储 | `protocol/models.go` 新增 `Thread` 等类型，`Bot` 移除会话字段；`store` 新增 `threads.json` 读写（原子替换）、`schema.json` |
| 1.2 | 一次性迁移 | `store` 新增迁移器（§6.3），含备份、幂等、`PruneOrphanedState` 新旧命名识别 |
| 1.3 | 运行目录与启动器 | `adapter` 新增按 Thread 的 provision：生成 `RunDir` 内三层合成 `AGENTS.md` 与各引擎配置；`LaunchCommand(thread, …)` 按 `LaunchMode` 与能力矩阵拼参数；claude-code / pi 预分配会话 ID |
| 1.4 | 执行意图与对账 | `engine_runtime.go` / `engine_reclaim.go`：`Thread.Run` 先写后启、代次、启动对账（§3.6） |
| 1.5 | 投递路由 | `engine_dispatch.go`：先定 `threadId` 再决定追问 / 排队 / 新开；同话题串行、跨话题并行；并发上限暂不提供；取消与中断只作用于目标话题 |
| 1.6 | Hook / MCP 绑定 | `engine_hooks.go` / `engine_mcp.go`：终端名 → `(threadId, generation)` 绑定表；旧代次回调丢弃；Hook 回写外部会话 ID 到 Thread |
| 1.7 | 周边按话题改造 | 定时任务（主会话 → 默认话题；独立会话 → schedule 话题）、IM（默认话题）、IdleReclaim、`topics/` 归档（带 `threadId`）、协作板已读 / 待唤醒水位从 Bot 改为话题 |
| 1.8 | MCP 工具 | `bot_message_send` 加 `thread` 参数与返回值、支持发给自己；新增 `bot_message_cancel`；同发起方同话题的纠偏并入（§4.4） |
| 1.9 | Protocol v12 & 群聊清理 | `LuluBotKit` 模型 / 事件 / 请求；`docs/protocol-v12.md`；握手版本与错误文案；彻底移除已弃用群聊的协议面、服务端编排与双端 UI（保留磁盘历史数据） |
| 1.10 | 客户端 | `EngineMirror` / `ConversationModels` / `ComposerDrafts` / `ConversationMountPool` 改按 `threadId` 索引；话题切换菜单与新建话题（Mac + iOS） |

**P1 验收标准（任一不通过即不进入 P2）**：

1. 同一个 Bot 同时开话题 A、B：A 处于等待审批阻塞时 B 正常推进；追问 A、取消 A 不影响 B。
2. 同一 Bot 两个话题指向同一目标目录时都能运行，后到者收到 worktree 建议提示。
3. 重启 server 后 A、B 各自恢复到自己的外部会话；Codex / AGY 未绑定会话的话题冷启动并带入本话题最近问答，生成的命令中不出现 `--last` / `--continue`。
4. 构造旧代次（含终端回收或重启再启动后）的 Hook、`reply`、卡片回调，全部被丢弃不写入当前执行；构造处于 `stopping` 状态的重启对账场景，server 启动后继续停完该终端并清空 `Run`。
5. 默认话题（36 位 UUID）与新建话题的终端名均 ≤ 32 字符且唯一，可经持久化绑定表准确反查完整 `(threadId, generation)`。
6. 迁移后：每个 Bot 的历史对话、未读位置、置顶、草稿完整出现在默认话题；定时任务照常触发。
7. 子代理汇报超过唤醒上限时熔断（P0.1 回归）。
8. 任意话题运行前后，对目标目录做文件树快照比对，LuluBot 未写入任何文件（覆盖 4 引擎）。
9. v11 客户端连接 v12 server 收到 `protocol_mismatch` 与升级提示，不会以降级模式连上。
10. Bot 给自己 `bot_message_send(thread="new")` 能开出并行话题，结果回传到发起话题。

### 7.2 P2：Project 与共享看板（范围）

- `Project` 实体与 `projects.json`（缺失视为空库，损坏报错保留原件拒绝覆盖）；`Bot.ProjectID`；`bot_create(project)`；成员邀请；`Dir` 拒绝落入 LuluBot 托管数据目录。
- 项目层指令（引用）与项目记忆命名空间。
- 项目看板：`board.jsonl` 事件 schema（§4.1）、协作总线投影（§4.2，卡片已按 ADR 移除）、星型主干 + 单跳用户直派拓扑与按用户回合预算（§4.3）、`board_post` / `board_snapshot`。
- 取消隐式项目：非项目协作沿用按根任务看板，与项目看板共用唯一引擎（§4.5）。
- 归档流程（§5.3，取消存量任务 + `stopThreadRun` 停终端、不关闭话题，启动续做 `archiving`）。
- 双端：项目分区、项目概览列表、归档确认。

**P2 验收要点**：从 Mac 给项目角色派单，在 iOS 项目主页看到派单话题、点进去追问、归档；同一长期 Bot 在项目内并行两条话题、在项目外另有一条，归档只停前两条；外部目录（含脏 worktree）归档前后完全一致；成员在用户直接发起的任务中可向同项目其他成员单跳直派，他人派单任务里的二次转派被拒并点名上游与项目负责人；删除 `board-state.json` 仅靠重放 `board.jsonl` 重建后，不重复唤醒且唤醒预算不重置；`projects/<id>/files/` 不包含任何状态或进度文件。

### 7.4 ADR 落地：事项 = Thread（2026-12-27）

契约见 `docs/adr-thread-as-work-item.md` §5–§6。三步各自独立合入；每个行为改动先写失败测试再实现。

#### Step 1：服务端（v12 内只做加法）

| # | 任务 | 主要位置 |
| :--- | :--- | :--- |
| 1.1 | `Thread.DispatchedByBotID`（`dispatchedByBotId`），派单话题创建时写入 | `protocol/threads.go`、`engine_mcp_bots.go` |
| 1.2 | `reply` 新增 `close?`（三态）：缺省时派单会话按 ADR §5.2 四条件自动关闭（回传即关），`close=false` 保持开放，`close=true` 显式关闭并在不满足时提示忽略；落盘 closed + 广播；不打断当前轮，本轮结束后回收终端；空闲回收兜底处理「closed 且 `Run != nil`」；`bot_message_send(thread=<id>)` 复用已关闭派单会话时共用重开逻辑自动重开 | `mcp/toolbox.go`、`mcp/backend.go`、`engine_mcp.go`、`engine_threads.go`、`engine_mcp_bots.go`、`engine_reclaim.go` |
| 1.3 | 空闲回收与孤儿回收只关闭**非项目**派单话题；项目派单话题只停终端 | `engine_reclaim.go` |
| 1.4 | 新增 RPC `reopenThread`、`listClosedThreads`（分页契约见 ADR §5.3）；如果 `lulubot thread` CLI 已有 close，同步补上 `reopen` 与 `list --project --closed`，保持 CLI 与 RPC 对等 | `engine_rpc.go`、`engine_threads.go`、CLI |
| 1.5 | `board_post` 移除 `card` 参数，只写 note；删除自动标题的「进展卡复用」分支（`autoTitleCardMaxRunes`） | `mcp/toolbox.go`、`engine_project_board.go`、`engine_auto_title.go` |
| 1.6 | `board_snapshot` 改为从 Thread 派生（格式见 ADR §5.5）；`project_list` 统计改为开放话题 / 工作中 / 等确认 | `engine_project_board.go`、项目 MCP |
| 1.7 | 归档预检删除卡片循环 | `engine_projects.go` `projectArchiveBlockersLocked` |
| 1.8 | 托管指令中的项目看板说明与关闭 / 新话题规则（ADR §5.8） | `adapter/instructions.go` |

验收：

- [ ] 派单话题的 `dispatchedByBotId` = 发起 Bot；用户话题和存量话题没有这个字段。
- [ ] `reply` 的 close 三态：缺省时只有「Bot 派单 + 本人开放派单会话 + 活跃项目 + 无其他未完成任务」才自动关闭，其余情况静默保持开放；显式 `close=true` 不满足时 reply 成功并提示已忽略；显式 `close=false` 保持开放；用户发起的任务永远不会被关闭。
- [ ] 已关闭派单会话经 `bot_message_send(thread=<id>)` 自动重开并投递（终端未回收 / 已回收均可），会话回到开放列表并广播、历史任务恢复热内存；已关闭的非派单会话以及权限或门禁被拒时不重开。
- [ ] 关闭不中断当前轮（回归：reply 之后 Agent 还有收尾输出，不被杀掉）；本轮结束后终端被回收，话题从快照 `threads` 中移除。
- [ ] 项目派单话题空闲超时后终端停止、话题仍然 open；非项目派单话题的行为不变。
- [ ] `reopenThread`：只对活跃项目中非默认的 closed 话题生效，幂等；归档项目和默认话题被拒绝。
- [ ] `listClosedThreads`：排序、`limit` 缺省 30 / 上限 100、`cursor` 翻页无重复无遗漏，排除系统后台话题。
- [ ] `board_post` 的工具 schema 里没有 `card`；仍然带 `card` 调用时直接拒绝，返回「卡片已停用，事项请用话题承载」，不落盘。
- [ ] `board_snapshot`：状态取值和排序正确，最多 30 行；Lead 看用户话题时没有「最近回复」；成员只看到自己的话题；历史 card 条目按 note 渲染。
- [ ] 归档阻塞项里没有「卡片」字样。
- [ ] 星型主干 + 单跳用户直派 / 预算 / 熔断 / 已读重放的既有回归测试全部通过；删掉 `board-state.json` 重放后预算不被重置。
- [ ] `go test ./...` 与 `go vet` 通过。

#### Step 2：双端 UI

| # | 任务 | 主要位置 |
| :--- | :--- | :--- |
| 2.1 | 客户端模型：`projectHomeRows`、已关闭分页缓存、`reopenThread` / `listClosedThreads` 封装、懒创建发送编排；新增 `Thread.dispatchedByBotId` 解码 | `LuluBotCore`、`LuluBotKit`、`LuluBotClient/ProjectMirror.swift` |
| 2.2 | 共享组件 `ProjectHomeView` / `ProjectThreadRow`；`ProjectInfoView` 的成员行增加「新话题」 | `LuluBotDesign` |
| 2.3 | iOS：点项目 push `ProjectHomePage`（`+` / `i`）；聊天页项目话题与单聊一致；删除 `ProjectProgressPage.swift`、`ProjectMemberTopicsSheet`、`ProjectHeaderCapsuleView` | `Apps/iOS/LuluBotiOS/*` |
| 2.4 | Mac：`AppState` 新增「项目主页」导航目的地；主区内导航和 `‹` 返回；顶栏删除项目胶囊分支、成员与话题、进展 popover 和受阻橙点；侧栏橙点改为等你确认 | `Sources/LuluBot/UI/ChatWindowPanes.swift`、`BotRailView.swift`、`AppState` |
| 2.5 | 删除落点 / 续聊逻辑（`projectLandingThread` / `projectResumeThread` / `lastVisitedThreadByProject`）；项目列表第二行摘要去掉卡片兜底 | `ProjectMirror.swift` |

验收（真机或模拟器截图）：

- [ ] iOS 与 Mac：点项目都进入项目主页；每一行点进去只到它自己的话题；任何界面都没有「卡片 / 进展」字样。
- [ ] 开放话题排序为等你确认 > 工作中 > 最近活跃；派单话题显示「派单方 → 成员」。
- [ ] `+` 新建后不发消息直接返回，主页不出现空话题；发出首条消息后话题出现，默认负责人为 Lead。
- [ ] 项目信息中某个成员行的「新话题」，会和该成员开出一条话题。
- [ ] 左滑关闭后，话题进入「已关闭」；展开「已关闭」能分页加载；在已关闭话题里发消息会自动重新打开并送达。
- [ ] 聊天页顶栏与单聊一致（只有标题和成员），返回回到项目主页；Mac 再点项目图标也回到主页。
- [ ] 归档中 / 已归档项目：主页和聊天页只读，没有 `+`、输入框和滑动操作。
- [ ] 深色 / 浅色模式与动态字体下布局正常；Mac 最小窗口宽度 520 下不截断。
- [ ] `swift build`、`swift test` 和 iOS 工程构建通过。

#### Step 3：卡片彻底清理与收口（升到 v13）

| # | 任务 |
| :--- | :--- |
| 3.1 | 服务端删除 `BoardCard`、`ProjectBoardSummary`、卡片常量、写前校验、`BoardState.Cards`、`projectBoards` 快照与事件字段；重放遇到历史 `kind=card` 只推进水位和去重 |
| 3.2 | 客户端删除 `BoardCard` 模型、解码、`projectBoards` 镜像、`projectCards` / `projectProgressCounts` / `projectThreadId(for:)` / `hasUnread(for:card)` / `ProjectProgressCounts` / `ProjectOverview.progress`、`ProjectProgressListView` / `ProjectCardStatusDot` / `ProjectProgressBadge` / `ProjectProgressMenuText` / `ProjectHeaderCapsule` / `ProjectMemberTopicsView` |
| 3.3 | 删除或改写卡片相关测试（如 `project_board_card_derived_test.go` 和 P2 验收测试中的卡片用例） |
| 3.4 | `protocol.Version` 与 Swift 端 `EngineProtocol.version` 升到 13；`docs/protocol-v13.md` 状态改为生效；Mac App、iOS 与远程 server 同步发版 |

验收：

- [ ] `rg -n 'BoardCard|projectBoards|ProjectBoardSummary|BoardCardDone|projectCards' server Sources Apps` 没有任何结果（文档与历史测试数据除外）。
- [ ] 用包含历史 `kind=card` 的真实 `board.jsonl`（本项目这份）冷启动重放：不报错，`lastSeq`、已读水位和唤醒预算与清理前一致。
- [ ] v12 客户端连接 v13 server 时收到 `protocol_mismatch` 和升级提示。
- [ ] 服务端与双端全部测试、构建通过；Step 2 的截图验收重跑一遍。

### 7.3 P3：收尾（只定边界）

- 依据 P1/P2 运行数据评估：subagent 是否由「给自己开话题」完全吸收；目录写互斥是否升级为强制。
- 清理旧 `bots/shared/<rootTaskId>/` 数据的展示路径。
- 原生多列看板、Lumi 自动路由到项目、模板库：按实际需求再立项。

---

## 8. 已拍板确认的边界（2026-12-26）

1. **群聊清理**：v12 **彻底清理**已弃用群聊的协议面、服务端运行态与双端 UI（磁盘历史数据保留）。
2. **IM 投递目标**：固定投到 Bot 的**默认话题**（P1 不按飞书会话拆话题）。
3. **并发默认值**：每 Bot 活跃话题数与每服务器活跃终端数**默认不做限制**，并发上限配置位**暂不提供**（遇到真实瓶颈再评估；单 Thread 内仍严格串行）。
4. **同目录并发写**：P1 **只提示建议用 worktree，不强制阻断**。
5. **归档后的项目角色记录**：停服并撤销工具权限后**保留 Bot 记录**（用于历史署名与只读查看）。
