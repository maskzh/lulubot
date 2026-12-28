# ADR：界面术语「话题」→「会话（Session）」

- 状态：已采纳（2026-12-27 用户拍板）
- 作者：Claude（架构师）｜发起：Lumi
- 基线：`main@dc496bc`
- 修订对象：`AGENTS.md`、`docs/PRD.md`、`docs/server-client.md`、`docs/adr-artifacts.md`；历史文档 `docs/rfc-projects-and-threads.md`、`docs/adr-thread-as-work-item.md`、`docs/protocol-v11.md`、`docs/protocol-v12.md`、`docs/protocol-v13.md` 仅加术语横幅

---

## 1. 背景

代码里的 `Thread` 本来就是 Agent 的 session 容器：

| 证据 | 位置 |
| --- | --- |
| 每个 Thread 持有自己的外部 Agent session（`Session.ExternalID`）、终端 `Run`、`AgentID` | `server/internal/protocol/threads.go` |
| 「在终端 / Rex 中打开会话」（⌥⌘T）打开的就是当前 Thread 的终端 | `KeyboardShortcuts.swift` |
| 定时任务参数 `session_mode: main / isolated`，UI 文案「主会话 / 独立会话」，分别指向默认 Thread 和 `thread-<scheduleId>` | `BotSchedule.swift`、`toolbox.go` |
| 协议事件已叫 `sessionTitles`，按 Thread 索引 | `engine_topic_archive.go`（`EventSessionTitles`） |
| RFC 当初选「话题」只是因为沿用现有「新话题」的叫法，而那个「新话题」原意是清空上下文 / 开新 Agent session | `rfc-projects-and-threads.md` |

同一个对象在新建入口叫「话题」，在终端、定时任务里叫「会话」。本次改的是**产品术语和文案**，让一个概念对应一个词；`Thread` 模型、协议、存储、MCP 参数名一律不动。

真正的冲突只有在 Bot 级入口：iOS 首页列表和搜索里，「会话」曾指一个 Bot 的单聊入口（「暂无会话」「搜索会话与项目」「更多会话」）。这一处必须改成「对话」，否则会出现「会话里有会话」；iOS Tab 已经叫「对话 / Chats」，直接复用。

## 2. 统一术语表

| 中文 | English | 代码 / 协议（不动） | 定义 |
| --- | --- | --- | --- |
| **对话** | Chat(s) | `Bot` + `ConversationRef`（列表行） | 用户和某个 Bot 的单聊入口，即首页列表的一行。一个对话里有一条主会话，加上用户自己新建的若干会话 |
| **会话** | Session | `Thread` / `threadId` | 一条独立上下文的聊天线，对应一个 Agent session 谱系（外部 session ID 可因开启新话题或轮换而更替，会话本身不变） |
| **主会话** | Main Session | `ThreadKind.default`，`id == botId`，`IsDefault()` | 每个 Bot 唯一、不可关闭的会话；定时任务 `session_mode=main` 跑在这里 |
| 新会话（默认标题） | New Session | `defaultUserThreadTitle` | 用户新建、尚未自动命名时的标题 |
| **项目会话** | Project Session | `Thread.projectId != nil` | 属于某个项目的会话；项目主页 = 本项目会话列表 |
| **派单会话** | Dispatch Session | `ThreadKind.dispatch` | Bot 通过 `bot_message_send` 给另一个 Bot 新开的会话；界面显示为「Lumi → Claude」，一般不单独命名 |
| **独立会话**（定时任务模式）/ **后台定时会话**（指代那条会话） | Isolated / Schedule Session | `ThreadKind.schedule`、`thread-<scheduleId>` | 定时任务独占的后台会话；模式选项叫「独立会话」，通知和终端入口里叫「后台定时会话」 |
| **后台会话** | Background Session | `isSystemBackground` | 不进用户列表的会话统称，即独立定时会话加上非项目派单会话 |
| **开启新话题** | New Topic | `TaskStatusContextReset` | 主会话不变，只更换底层 Agent session；不是新建会话；分隔线显示「新话题 · 时间」 |
| 关闭 / 重新打开会话 | Close / Reopen Session | `closeThread` / `reopenThread` | 搜索标记与错误提示用「已关闭」 |
| 群聊 | Group Chat | `Group` | 独立概念，不是会话的容器；开发文档可写「群聊的 Agent 会话」，界面不写 |
| 任务 | Task | `DispatchTask` | 一条用户消息、若干补充和一次 `reply`；界面基本不出现 |

## 3. 为什么用「主会话」而不是「默认会话」

1. **已经在用且指向同一对象**：定时任务 UI「会话模式：主会话」、参数 `session_mode: main`、AGENTS.md 空闲回收「单聊主会话」都指默认 Thread；叫「默认会话」会让同一对象出现两个名字。
2. **语义更准**：「默认」暗示可替换、可设置，而这条会话常驻、不可关闭、承载 Bot 的长期上下文，「主」更贴切。
3. **英文现成**：定时任务已用 `Main`，统一为 Main Session。
4. **代码不动**：保留 `ThreadKind.default`（线协议值 `"default"`），只在注释和术语表注明「界面称主会话」。

## 4. 禁用与慎用规则

- 「话题 / Topic」不再指代 Thread（Thread 已统一叫「会话」），只专指主会话内原地重置底层 Agent session 的动作「开启新话题 / New Topic」，分隔线显示「新话题 · 时间」。禁止用「话题」指代 Thread（落盘目录 `topics/` 除外，见 §6）；托管指令与项目上下文仍不得出现「话题」（`terminology_guard_test.go` 守卫）。
- 不要用「会话」指一个 Bot 的列表入口，这时用「对话」；不要用「会话」指飞书聊天，这时用「飞书聊天 / IM 聊天」。
- 动作统一用「新建会话」；「开启新话题」与「新建会话」是两个动作，一个是在主会话内原地重置底层 Agent session，一个是新开一条 Thread，不能混写。用户可见文案不再使用旧称「清空上下文」；「新会话」只作默认标题和菜单短标签。
- 切换 Agent 的实际行为是在主会话里**原地开启新话题**（`switchBotAgent`：`cur.Session = none` 加 `newContextResetTask`），不会新建会话；相关文案为「切换并开启新话题 / Switch & Start New Topic」，说明写「切换后会开启新话题，聊天记录和记忆都会保留。 / Switching the Agent starts a new topic. Chat history and memory are kept.」。
- 群聊 followup 中的「也可能是新话题」是自然语义（指另一件事），不是 Thread，不能改成「新会话」，否则 Agent 会误以为要新建会话。
- 不能整体按词替换：`photoPickerPolicy` 含 `topic` 子串；测试夹具里的「项目话题」「短话题」只是业务数据，不用改。

## 5. 分层改动边界

| 层 | 改 / 不动 |
| --- | --- |
| Swift 用户可见文案 `L("…")` | **改**：Thread 级「话题」全部改为「会话」；Bot 级「会话」改为「对话」；已是 Agent session 语义的「会话」（打开会话终端、会话尚未启动、后台定时会话通知、主会话 / 独立会话等）保持不动；切换 Agent 文案按 §4 修正 |
| Swift UI / 辅助层 `topic*` 标识符 | **改为 `thread*`**，如 `startNewTopic` → `startNewThread`、`TopicSwitcherPresentation`、`BotTopicBadge`、`LULUBOT_DEBUG_SHOW_TOPICS` → `LULUBOT_DEBUG_SHOW_THREADS`；核实过均无持久化 |
| Go 用户可见文案 | **改**：错误提示、CLI 输出、Bark、`board_snapshot`（如「开放话题（N）：」→「开放会话（N）：」）、`engine_project_board.go` 的 `topicLines` 等改为 `thread*`；`engine_topic_archive.go`、`topicArchive*`、`searchTopic*`、`archive` 包的 `topics` 因绑定磁盘契约**保留**，文件头注明「`topics/` 为历史目录名，内容按会话归档」 |
| Bot 托管指令与 MCP 工具描述 | **改文案，不改参数名**：`instructions.go`、`toolbox.go` 的 description；MCP 参数（`thread` / `task_id` / `session_mode`）、工具名、JSON 结构不动 |
| 现行文档（AGENTS.md、PRD、server-client） | **改** |
| 历史文档（RFC、ADR、protocol-v11/12/13、adr-artifacts） | **不改正文，只加术语横幅** |
| `Thread` 模型、`Thread.Session`、`EngineSession`、Protocol v13 RPC 与事件、SQLite schema、CLI 子命令 `lulubot thread` | **完全不动，不升协议版本** |
| 落盘目录 `bots/<id>/topics/` | **不动**，只改说明文案，记为债务（§6） |

**代码标识符原则**：标识符对齐领域模型 `thread`，不改成 `session`。`session` 在代码里已被三个对象占用：`Thread.Session` / `ThreadSession`（外部 Agent session 绑定）、`EngineSession`（客户端与 server 连接）、`sessionTitles` / `BotSessionHeader` / `sessionCapsule`。界面词与代码词的映射由术语表承担，与代码叫 `Thread`、界面曾叫「话题」同源。`ThreadKind.default` / `IsDefault()` / `isDefault` 及 `Conversation*`（如 `ConversationRef.conversationId` 实际是 threadId）本次不动，不扩大范围。

**默认标题兼容约束**：持久化的默认标题 `defaultUserThreadTitle` 由「新话题」改为「新会话」时，必须处理存量数据。自动命名逻辑按字面比较该标题（`engine_auto_title.go`、`engine_dispatch.go`）。处理方式：常量改为「新会话」，新增 `isDefaultUserThreadTitle(title)` 同时认新旧两个值，三处比较改用它；存量数据不回写。漏掉则存量标题为「新话题」且 `TitleAuto=false` 的会话永远不会被自动命名。

**对 Agent 行为的影响**：参数名和工具名不变，调用协议零影响。存量 Bot 的 AGENTS.md 托管块要 reload 或重启后重新渲染，过渡期新旧词混用不产生歧义；Bot 记忆里的「话题」字样不做迁移。

## 6. 债务登记：落盘目录 `bots/<id>/topics/`

`topics/` 是磁盘契约：`search.go` / `sql_search.go` 建索引、归档导出导入以及所有 Bot 的长期习惯与记忆都依赖它，改名需要迁移全部 Bot 工作区而收益只是名字好看。本次**不改目录名**，显式登记为债务：以后会话归档迁入 SQLite（SQLite 存储阶段 B 之后）时再统一去掉该目录。

## 7. 实施拆分

| PR | 范围 | 前置条件 |
| --- | --- | --- |
| **PR0（本文档）** | 新增本 ADR；AGENTS.md 术语小节与术语改写；历史文档加横幅 | 纯文档 |
| **PR1 客户端** | Swift 文案（Thread 级「话题」→「会话」、Bot 级「会话」→「对话」、切换 Agent 文案）；`topic*` 标识符改为 `thread*`；测试断言与守卫测试 | 待在途双端 UI 分支（如 `feat/artifacts-refactor`）收口后开干，避免同改 UI 冲突 |
| **PR2 服务端** | Go 文案、托管指令、MCP 工具描述、默认标题兼容与 `thread*` 标识符；Go 测试断言与守卫测试 | 待在途 `server/` 分支（`feat/artifacts-refactor` 与 `feat/stage-b-actor-outbox`）合入后按序推进 |

PR1 与 PR2 放进同一个版本，Mac 与 iOS 一起发。
