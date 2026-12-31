# LuluBot 工程与设计规范（AGENTS.md）

> 品牌名统一为 **Lulu Bot**（各语言相同，不做本地化，代码里用 `L10n.appName`），不再使用中文名「鹿鹿」；代码标识符、文件与 bundle 名仍是 `LuluBot`。

本文档供在本仓库中进行研发、重构与自迭代的开发者及编码 Agent（Claude Code / Codex / AGY 等）共同遵守。

---

## 术语约定

界面与文档统一使用下表术语（完整定义、禁用规则与代码对照见 [`docs/adr-session-terminology.md`](docs/adr-session-terminology.md)）。代码里的 `Thread`、协议字段、MCP 参数与落盘目录名保持不变。

| 中文 | English | 代码 / 协议（不动） | 含义 |
| --- | --- | --- | --- |
| **对话** | Chat(s) | `Bot` + `ConversationRef` | 用户和某个 Bot 的单聊入口，即首页 / 侧栏列表的一行 |
| **会话** | Session | `Thread` / `threadId` | 一条独立上下文的聊天线，对应一个 Agent session 谱系 |
| **主会话** | Main Session | `ThreadKind.default`（`id == botId`） | 每个 Bot 唯一、不可关闭的会话，定时任务 `session_mode=main` 跑在这里 |
| **新会话** | New Session | `defaultUserThreadTitle` | 新建会话的默认标题（兼容旧值「新话题」） |
| **项目会话** | Project Session | `Thread.projectId != nil` | 属于某个项目的会话 |
| **派单会话** | Dispatch Session | `ThreadKind.dispatch` | Bot 通过 `bot_message_send` 给另一个 Bot 新开的会话 |
| **独立会话 / 后台定时会话** | Isolated / Schedule Session | `ThreadKind.schedule`、`thread-<scheduleId>` | 定时任务独占的后台会话（模式选项叫「独立会话」，通知与终端入口叫「后台定时会话」） |
| **后台会话** | Background Session | `isSystemBackground` | 不进用户列表的会话统称（独立定时会话 + 非项目派单会话） |
| **开启新话题** | New Topic | `TaskStatusContextReset` | 主会话不变，只更换底层 Agent session；不是新建会话；分隔线显示「新话题 · 时间」 |
| 关闭 / 重新打开会话 | Close / Reopen Session | `closeThread` / `reopenThread` | 搜索标记与错误提示用「已关闭」 |

- 「话题 / Topic」不再指代 Thread（Thread 已统一叫「会话」，落盘目录 `topics/` 除外），只专指主会话内原地重置底层 Agent session 的动作「开启新话题 / New Topic」，分隔线显示「新话题 · 时间」；托管指令与项目上下文仍不出现「话题」（`terminology_guard_test.go` 守卫）。不要用「会话」指 Bot 列表入口（用「对话」）或飞书聊天（用「飞书聊天」）。
- 动作统一说「新建会话」；「开启新话题」与「新建会话」是两个动作，不能混写，用户可见文案不再使用旧称「清空上下文」。
- 切换 Agent 是在主会话里**原地开启新话题**（更换底层 Agent session），不是新建会话；确认按钮为「切换并开启新话题 / Switch & Start New Topic」，说明为「切换后会开启新话题，聊天记录和记忆都会保留。」。

---

## 1. 模块与目录职责

| Target | 路径 | 职责 |
| --- | --- | --- |
| `LuluBotCore` | `Sources/LuluBotCore/` | 零 AppKit/SwiftUI 依赖的纯业务逻辑：模型（`Bot` / `ExternalAgent` / `DispatchTask` / `InlineToken` / `KeyboardShortcuts` / `MarkdownDocument` / 客户端 IM 模型 `IMModels`）、存储（`BotStore`）、运行时（`HerdrCoreRuntime` / `RexLauncher`）、调度与协作（`BotDispatcher` / `BotCollaboration` / `SubagentCoordinator`）、Mac 系统能力调用的请求 / 结果（`SystemActionRequest` / `SystemActionResponse`）、工作区注入（`WorkspaceProvisioner`） |
| `LuluBotKit` | `Sources/LuluBotKit/` | server 与客户端共用的 Protocol v16 显式 JSON-RPC 协议（`EngineRequest` / `EngineReply` / `EngineEvent` / `EngineSnapshot`）、SwiftNIO 传输（`FrameTransport`：本机 unix socket 一行一个 JSON，远程 WebSocket `/v1` 一帧一个 JSON）与客户端 `EngineClient`（连接、断线重连并按事件位置补发；App 类客户端拉起 / 替换本机 `Contents/Helpers/lulubot server`、拉快照、收事件并执行 Mac 系统能力，移动类客户端（`mobile`，iOS）只拉快照、收事件，不承接 Mac 系统能力，工具类客户端只发请求；远程连接可读写 server 上的文件） |
| `lulubot`（Go Server） | `server/` | Go 1.27 单二进制，统一承载常驻后端与命令行工具：业务引擎 `engine.Engine`（herdr 事件跟随与状态同步、任务生命周期、群聊、定时任务、飞书 IM 与卡片回调、语音转文字提供商（DeepSeek / Magpie）、密钥存储、制品 HTTP 托管（网页严格沙箱与媒体 Range）、内嵌 Tailscale `tsnet` 节点）、MCP 工具表与本机 Streamable HTTP MCP 入口（`127.0.0.1:7789`，`POST /mcp/<Bot id>`，校验 `~/.lulubot/run/mcp-token`、拒绝带 Origin，起不来时退回 `lulubot mcp serve` stdio 兜底）、命令行客户端（`status` / `tasks` / `send` / `settings` / `bot` / `agent` / `chat` / `surface` / `subagent` / `group` / `schedule` / `tailnet` / `artifact` / `transcribe` / `reload` / `refresh` / `stop`）以及外部 Agent 钩子子命令（`hook` / `statusline`）。在 `~/.lulubot/run/server.sock`（及 `--listen` / `--tailnet` 的远程 WebSocket）上对外服务，并把 Mac 系统能力调用转给在线的 App（架构见 `docs/server-client.md`）。macOS 打包为 `Contents/Helpers/lulubot`，Linux 用 Go `CGO_ENABLED=0` 交叉编译静态单二进制（`scripts/linux/build.sh`，CI 见 `.github/workflows/linux.yml`，部署见 `docs/deploy-linux.md`） |
| `LuluBotClient` | `Sources/LuluBotClient/` | Mac 与 iOS 共用的客户端状态层，零 UI 框架依赖：`ServerConnectionPool` / `ServerConnection`（多服务器连接池：增量同步地址列表，每台服务器独立持有 `EngineSession`、`EngineMirror`、`ConversationModels` 与 `RemoteFiles`，并提供两端共用的跨服对话排序 `sortedConversations()`：置顶优先、同组内按最近更新时间倒序）、`ServerProfile` / `ServerProfileStore`（服务器注册表，持久化在 `UserDefaults` 的 `LuluBotServerProfiles`）、`ConversationRef`（跨服对话引用，复合键 `serverId|conversationId`）、`EngineMirror`（引擎状态镜像：按会话索引的任务、卡片、子 Agent、Bot 运行状态，事件合并与变化判定；置顶 `togglePin` / `setPinned` 只更新会话 `isPinned` 并发 `setConversationPinned`，不再维护手动排序数组）、`EngineSession`（持有 `EngineClient`、镜像与草稿，管理连接状态、快照应用；两端共用的操作入口：`perform`（发请求，失败提示）、`toast`（轻提示，含 server 推来的，自动消失；server 提示可带所属会话，经 `toast(visibleIn:)` 只在打开的正是该会话时显示，Mac 按聊天窗口当前会话、iOS 按导航栈最上层聊天页判断，与会话无关的照常全局显示）、`submitDraft`（发送草稿，防重复与空内容提示）、`createBot` / `createGroup`）、`RemoteFiles`（每连接独立的按需远程文件下载与缓存；视图经 `.environment(\.remoteFiles, ...)` 注入，不再有全局单例；打开 / 在访达显示由 Mac 端扩展）、`ChatTarget`（单聊 / 群聊对话对象）与群成员查询、`ComposerDrafts`（各会话草稿、引用、内联胶囊与待发送上下文，`EngineSession.sendDraft` 统一发送）、`@` 菜单目录 `mentionCatalog`、`GroupDraft`（新建群表单）、`ConversationMountPool`（Mac 与 iOS 共用的最近 10 个会话 LRU 视图保活与空闲预挂载调度）、`Bot.updatingProfile` |
| `LuluBotDesign` | `Sources/LuluBotDesign/` | Mac 与 iOS 共用的 SwiftUI 设计系统与聊天页：`BrandTheme` / `DS.*` 令牌、通用修饰符、头像（自定义图片经 `BotAvatarImages.load` 由各端注入）、状态徽标、`BreathingDot` / `ShimmerLabel` 思考态、`MarkdownCache` / `MarkdownBlockView`（Mac 专属的内联图片经 `MarkdownImageRendering.render` 注入）；聊天页的行模型 `BotConversationModel`（任务 → 时间线 → 扁平行，后台预编译）与行渲染 `TranscriptRowBody`（时间分隔、Bot 间胶囊、原消息引用、失败重试等），顶部 Liquid Glass 胶囊会话标题 `BotSessionHeader`（左侧头像 + 双行：非主会话上行为会话标题、下行为 Bot 名与 Agent / 模型摘要；主会话上行为 Bot 名、Agent 与徽标，下行为模型摘要）、用户气泡 `userBubbleSurface`、`ComposerSendButton`；群聊 `GroupAvatar` / `GroupSessionHeader` / `GroupSpeakerHeader`（成员发言的发言头：小头像 + 名字，同一成员连发只在第一条出现，正文与单聊同样通栏，拷贝 / 引用同样在正文下方）/ `GroupTypingRow`；A2UI 交互卡片 `InlineA2UISurfaceCard`（依赖 a2ui 的 SwiftUI 渲染库；表格 / 图表是 Lulu Bot 扩展组件库 `LuluA2UIExtensions`，schema 与数据解析在 LuluBotCore，视图在 `A2UIDataViews`，飞书卡片转换由 Go server `server/internal/im/` 完成）；`ConversationModels`（各会话对话模型缓存，事件写入镜像后只重算受影响的会话，两端共用）；项目主页 `ProjectHomeView` / `ProjectThreadRow` 与 `ProjectInfoView`（项目主页平铺开放会话并展示具体会话实时动态；项目信息只展示项目信息、成员、项目定时任务、添加成员与归档，其中项目定时任务分组由 `ProjectScheduleSectionView` 渲染，活跃项目可暂停/恢复、立即执行、删除并点击打开对应项目会话，归档项目只读，两端共用）。回复操作栏 `ReplyActionBar`（拷贝 / 引用 / 查看过程 / 时间：Mac 悬停显示，过程按钮仅该回复有 steps 时出现；iOS 不占位，改为回复长按菜单「拷贝 / 引用 / 选择文本 / 查看过程」）、`@` 菜单 `MentionMenuView`、文本详情弹窗（`.textDetailPopover(...)`，Mac 经窗口级 `MacSheetPresenter` 呈现居中 Sheet，气泡 / 输入框 NSTextView 胶囊用 `MacTextDetailSheet`）与拷贝图标按钮 `CopyIconButton` 两端共用；定时任务状态文案与颜色见 `ScheduleDisplay`。用户消息气泡 `UserMessageView`（内联胶囊、长消息折叠、IM 来源角标；点胶囊走环境 `openURL`，Mac 另注入 `fileLocationActions`）、等待处理浮层 `BlockedPromptCard` / `BlockedPromptDock`（终端入口由 Mac 注入）、`FlowLayout`、轻提示胶囊 `ToastCapsule`（两端都在顶栏下方居中、从顶部滑入：Mac 挂在聊天页顶部，iOS 挂在根视图顶部以便非聊天页也能显示全局提示）同样共用。回复附件里的图片缩略图与文件卡片（视频、音频等都用文件卡片，打开一律交给系统预览；`MediaCards.swift`，远程文件经 `RemoteFiles` 下载）两端共用，点按预览由各端注入（Mac Quick Look、iOS 下载后系统预览），「打开 / 在访达中显示」只在注入了 `fileLocationActions` 的 Mac 上出现；图片缩略图卡片也共用（缩略图读取经 `AttachmentThumbnails` 由各端注入），附件列表由各端以 platformRow 提供 |
| `LuluBot` | `Sources/LuluBot/` | macOS 26/27 原生桌面应用：窗口与快捷键编排（`LuluBotApp.swift` / `FloatingPanel.swift`）、多服务器状态层（`AppState.swift` + `AppState+Servers.swift` 通过 `ServerConnectionPool<ConversationModels>` 同时连接本机服务器 `ServerIdentifier.local` 与设置页添加的远程服务器；选中 / 聚焦对话与独立窗口均按 `ConversationRef` 路由；侧栏跨服混排沿用共享排序并支持右键置顶 / 取消置顶；本机连接负责拉起 `lulubot server` 与提供 Mac 系统能力，远程连接只连接并提示不可 attach）、原生服务（`AppNotificationService` / `MacSystemService` / `PermissionCenter` / `ContextCaptureService`）、Mac 专属设计扩展（`DesignSystem.swift`）、对话与设置视图（设置 › 服务器管理本机与远程服务器连接、图标与名称）；主区目的地统一为 `MainDestination` 枚举（`conversation` / `artifacts` / `projectsEmpty`，Mac 不设独立项目主页：项目会话以可折叠项目树直接嵌在左侧栏项目下，项目信息与新建会话在项目行快捷按钮 / 右键菜单 / Sheet 中完成，项目名旁橙点表示有等你确认的会话；左侧栏底部辅助按钮组首位「制品」进入主区 `ArtifactsMacView`，具体网页仍走独立预览窗 `ArtifactWebWindowController`） |
| `LuluBotiOS` | `Apps/iOS/` | iOS 26+ 原生 App（Xcode 工程，引用本仓库 SwiftPM 包）：只连接远程 server（`ws://地址:端口/v1`，`*.ts.net` 域名或 `https://` 地址走 `wss://`；可开内置 Tailscale `BuiltInTailnet`，tailnet 地址经 App 内节点的回环转发口连接），键盘收起时长按输入框说话（`ChatVoiceInput` / `VoiceRecorder` 只做采集与浮层；时长判定 `VoiceHold`、WAV 封装 `WAVAudio` 在 Core，识别经 `EngineSession.transcribeVoice` → `.transcribeAudio` → server 调语音转文字提供商，密钥只在 server），对话列表（新建 Bot / 群聊、置顶优先 + 最近更新时间倒序的跨服混排）、对话详情（点顶部头像进入：Bot 资料、Agent、Lead、新建会话、定时任务、子 Agent、删除；群名称、成员、删除）与服务器设置为 iOS 独立设计；聊天页与 Mac 共用 `LuluBotDesign` 的行模型、行渲染与外框组件，群聊发言头与 A2UI 交互卡片同样共用；iOS 端以 `ConversationNavigationHost`（原生 `UINavigationController` + 共享 `ConversationMountPool` 缓存空闲预热的 `ChatViewController`）承接导航，聊天页由原生 `ChatViewController`（`UICollectionView` + `TranscriptScrollEngine` + `ChatBottomDock`）承载，另提供附件与图片（经 `RemoteFiles` 下载后快速查看）和内联富文本输入框 `ChatComposerTextView`（草稿、引用、@ 成员、附件与发送全部走共享的 `ComposerDrafts` / `sendDraft`）；尺寸经 DS 令牌按平台倍率（16/13）与 Mac 同比，字阶相对用户设置下调一档，对话字号随系统字号缩放（`ChatFontSize.textScale`）；项目区导航为项目列表 → 独立项目主页 `ProjectHomePage` → 精简聊天页，懒创建草稿与已关闭会话自动重开走共享 `EngineSession`；`MobileState` 只管服务器地址、连接会话与 `ConversationModels`，操作、提示与草稿都在共享的 `EngineSession` |
| `Tools/tailnet` | `Tools/tailnet/` | iOS 内置 Tailscale 静态库源码（独立 Go module，mise 管 Go 版本）：`mobile/` 与 `node/` 编成 `LuluBotTailnet.xcframework`（`scripts/build-ios-tailnet.sh`，不入库）；桌面与 Linux 服务端已改由 `server/internal/tailnet/` 进程内直嵌 `tsnet`，设计见 `docs/tailnet.md` |
| `LuluBotCoreTests` / `LuluBotClientTests` / Go `server/...` | `Tests/` & `server/` | Swift Testing 客户端与跨语言联调测试套件 + Go 服务端全量单测与竞态检测 |

**两端共用约定（硬性）**：Mac 与 iOS 的能力只允许一套逻辑，避免分叉。
- 与平台无关的状态、命令、候选计算、发送流程放 `LuluBotClient`（如 `ComposerDrafts` 草稿 / 引用 / 胶囊 / `EngineSession.sendDraft`、`EngineMirror.mentionCatalog`）；两端都能用的视图放 `LuluBotDesign`（如 `ReplyActionBar`、`MentionMenuView`）。
- 各端只保留平台必需的薄壳：输入控件（Mac `NSTextView` 内联胶囊 vs iOS 内联富文本 `ChatComposerTextView`）、悬停 / 长按等交互触发方式、系统能力（截图、选区、文件面板）。
- 给一端加功能时，先把逻辑放进共用层，再在两端接入口；发现某端自带一份重复逻辑，可以直接重构 Mac 现有代码把它挪进共用层，不必保留旧写法。
- 各端状态层（Mac `AppState`、iOS `MobileState`）只放平台独有的东西：窗口、快捷键、系统能力、本机技能扫描、服务器地址；发请求、提示、发送、新建都调 `EngineSession`，不要再各写一份。
- Mac 专属能力（IM 渠道配置、功能开关、Agent 管理、系统权限、终端 / Rex）不进 iOS。

**单文件规模约定**：单个 `.swift` 文件尽量保持在 ~500 行以内；职责分化时按领域拆文件或 `extension` 文件（如 `AppState+Dispatch.swift`、`SubagentActivityView.swift`），避免重新长出巨石文件。

**不重复造轮子**：有系统能力就用系统能力，有现成组件就复用，界面优先用系统原生组件；自建前先确认系统与仓库里确实没有（如自建 NSPanel 浮层已改为系统 Sheet / 菜单、自建图片查看器已改为 Quick Look）。

**已弃用功能**：群聊（`BotGroup` / `GroupChat`）已弃用，不再维护和迭代。

---

## 2. 设计系统与 macOS 27 HIG 硬性红线

完整设计规范（色彩、尺寸、组件清单与交互状态）见 `docs/design-system.md`，总览图 `docs/screenshots/design-system.png`；本节只列硬性红线。

所有间距、圆角、描边、动效、控件高度、语义色**唯一数据源**在 `Sources/LuluBotDesign/`（`BrandTheme` / `DS.*`，Mac 与 iOS 共用一套规范）；`Sources/LuluBot/UI/DesignSystem.swift` 只放 Mac 专属部分（`WindowLayout`、`nsAccent` / `nsColor` 等 AppKit 桥接）。新增 UI 禁止散落魔法数字，两端都能用的组件放进 `LuluBotDesign`。

**尺寸令牌与平台倍率（类似 Tailwind 的档位表）**：
- 令牌一律按 Mac 点数书写，iOS 的平台倍率（`ChatFontSize.platformScale`，16/13）只在 `DesignTokens.swift` 的私有 `pt()` 里换算一次并四舍五入取整（macOS 原样保留精确点数）。局部尺寸按倍率缩放取整，视口容器宽度（`popoverWidth` / `imageMaxWidth` / `tableCellMaxWidth` 等）按 iOS 可用屏宽封顶（通过 `#if os(iOS)` 收敛基准点值，保证不撑破 375pt iPhone 屏宽）。组件（`LuluBotDesign`、`Sources/LuluBot/UI`、`Apps/iOS`）**禁止**引用 `platformScale`，也不写 `数字 * 倍率` 或手写 `16 / 13`。`DesignTokenUsageTests` 会扫描源码拦截违规。
- 组件只引用具名令牌与共享原语：
  - 间距用 `DS.Spacing`（2/4/6/8/10/12/16/20/24）；
  - 对话流块间距只由 `TranscriptSpacing.gap(prev, next)`（档位 `DS.TranscriptGap`：块内 / 同一发言人连续 / 消息之间（换发言人、跨任务统一）/ 分隔）给出，两端共用，采用「内容块零内边距、间距全用外补」模型：Builder 把相邻块间距按 `splitTop` / `splitBottom` 对半写入上行 `bottomPadding` 与下行 `topPadding`（总和恒等于原间距），首行顶部取列表顶部留白一半，末行下外补由两端列表按尾部上下文（尾行 / 操作栏 / 列表底）用 `splitBottom(listBottomInset)` 补齐，剩余一半作为列表外边距；尾行与列表首尾留白由两端列表调用同一组函数（测量与显示共用）；回复长按预览与定位高亮只框内容块容器（块 + 自身上下外补，不含列表首尾外边距）；Mac 悬停操作栏行计入其后的间距；
  - 圆角用 `DS.Radius`（浮动菜单行圆角 `DS.Popover.rowCornerRadius` 由 `cornerRadius - containerPadding` 派生，保证双端数学同心）；
  - 头像用 `DS.Avatar`（16/20/24/28/36/39/48/56/88）；
  - 全局页面底色用 `DS.Surface.pageBackground`（`#if canImport(UIKit)` 取 `pageBackgroundUIColor`，`#if canImport(AppKit)` 取 `pageBackgroundNSColor`）：浅色为 sRGB `#FCFCFC`（替代刺眼纯白），深色自动回退原生 `.systemBackground` / `.windowBackgroundColor`；iOS 通栏 `.plain` 列表须配合 `.scrollContentBackground(.hidden)` + `.background(...)` + 行 `.listRowBackground(...)`，原生分组表单（`Form` / `.insetGrouped`）保持系统原生分组灰底不动；
  - 卡片、角标等需要精确字号的地方用 `DS.FontSize`（11/11.5/12.5/13/14/16），其余用系统语义字号；
  - 行距用 `DS.Typography.lineSpacing` / `codeLineSpacing`；
  - 气泡用 `DS.Bubble`；
  - 控件尺寸用 `DS.Control`；
  - 内容宽高上限与少量专用尺寸用 `DS.Layout`；
  - 主动推送 / 定时任务 Callout 样式用 `DS.Proactive`；
  - 内联标签三大暖色语义层级（协作 / 能力 / 上下文）的跨平台明暗色板统一用 `DS.SemanticColor`；
  - **灰阶（中性色）只走一条梯度**，不在组件里调透明度、不按 `colorScheme` 手写明暗分支（`.primary` 与系统分级填充已自带明暗适配），`DesignTokenUsageTests` 守卫（禁止内联 `.fill.primary…quinary`、`Color(white:)`、以字面量调透明度的 `primary` / `secondary` / `white` / `black` / `gray`；具名常量与投影色除外，自绘拟物材质只豁免 IM 来源贴纸 `UserMessageView` 与 iOS 按住说话浮层 `ChatVoiceInput`）：
    - 前景只用系统四档 `.primary` / `.secondary` / `.tertiary` / `.quaternary`（正文 / 次要说明与未选中图标 / 占位图标与未勾选框 / 极弱提示），不写 `.primary.opacity(x)`；
    - 填充分三档（系统分级填充，Mac / iOS、浅色 / 深色各自由系统给值，层级恒定）：最浅 `subtleFill` / `hoverFill`（`.fill.quaternary`，内容内静态浅容器与悬停）→ 中 `infoBadgeFill` / `placeholderFill` / `iconHoverFill` / `pressedFill` / `menuHighlightFill`（`.fill.tertiary`，信息徽标与快捷键键帽、加载占位与骨架、图标按钮悬停、按下、菜单高亮）→ 深 `sidebarSelectionFill`（`.fill.secondary`，侧栏选中）；
    - 内容块底 `DS.Surface.blockFill`（代码块、表头、内容内卡片：A2UI 卡片、配置面板、引导检测区）是唯一的固定 RGBA 填充（浅色黑 3.5% / 深色白 6%，避免 iOS List 单元格里系统填充被抬升变深），与最浅档同属一级，不要在其上再叠中档徽标以外的灰底；卡片内输入框抬起底用 `fieldFill`（浅色白 76% / 深色白 5.5%）；
    - 不透明中性面：`pageBackground` / `sidebarBackground` / `sidebarSegmentTrackFill` / `sidebarSegmentFill` / `groupedCardBackground` / `artifactCoverFill`；
    - 描边由浅到深：`DS.Stroke.divider`（0.06，卡片 Header 分割、侧栏分割 `sidebarSeparator`）→ `subtleBorder`（0.10，卡片 / 徽标 / 键帽细描边）→ `controlBorder`（0.12，输入框、搜索框、未选中 chips）→ `hoverBorder`（0.22，悬停描边）；
    - 压在图片 / 视频上的深色蒙层统一 `DS.Surface.mediaScrim`（黑 55%，明暗一致）；非运行态圆点（未配置 / 未启用 / 未连接 / 暂停）统一 `DS.StatusColor.offline`；
    - 新场景先就近归入上述档位，确实不够再在 `DesignTokens.swift` 加具名令牌（附中文用途注释），不要在组件里新造灰值。
  - 「点击查看原文 / 全文」类文本详情弹窗只能用统一入口（`TextDetailPopover.swift`）：SwiftUI 视图用 `.textDetailPopover(isPresented:text:header:)` / `.textDetailPopover(token:)`（Mac 经窗口级 `MacSheetPresenter` 呈现居中原生 Sheet，iOS 可拖动高度的 sheet），Mac 气泡 / 输入框 NSTextView 里的胶囊用 `MacTextDetailSheet.present(...)`（同一个 `MacSheetPresenter` 与内容视图）；Mac Sheet 顶部关闭按钮与拷贝按钮同排并支持 Esc，禁止自建 NSPanel 浮层或在其它文件直接构造 `TextDetailPopover`（`DesignTokenUsageTests` 守卫）。拷贝图标按钮统一复用 `CopyIconButton`（文案统一用「拷贝 / 已拷贝」，拷贝后同色打勾）。
  - 对话里「点开看详情」（过程步骤、已提交卡片）统一用 `.transcriptDetail(...)`：Mac 经窗口级 `MacSheetPresenter` 呈现居中 Sheet（不挂到 NSTableView cell 的 NSHostingView 上），iOS sheet，**不在对话里原地展开**（原地改行高会与贴底、行高测量、列表动画打架）；已提交卡片在对话里只显示标题与提交内容摘要（`BotSurface.submissionSummary`）。
  - **Mac 居中弹窗统一用原生 Sheet**：Bot 详情（`BotInfoSheet`）、项目信息（`ProjectInfoSheet`）、新建项目、快捷键一览与对话内 / 文本详情 Sheet 均走 `.macSheet` / `MacSheetPresenter`；支持点击 Sheet 外遮罩关闭（共享 `MacSheetBackdropDismissMonitor`，仅在 Sheet 可见、`attachedSheet == nil`、事件命中父窗口且落点在 Sheet 外时关闭并吞掉事件，不误拦菜单与嵌套确认框），尺寸按 `MacSheetSizing` 三档（`.detail` / `.form` / `.compact`）随父窗口尺寸等比伸缩，受上下限与安全边距封顶，呈现期间父窗口缩放时实时跟随（`MacSheetPresenter` / `MacSheetLayout`）。仅设置页「更换服务端图标」小网格 `.popover` 与 `@` 提及 `AnchoredPanel` 保留。
  - Markdown 正文只有一套渲染：原生 `TranscriptMarkdownView`（Lakr233/MarkdownView，主题只在这里配置）；SwiftUI 里嵌入用 `NativeMarkdownText`（群聊发言、等待处理说明），独占一段的图片按 `MarkdownDocument.segments` 切出后用图片视图显示。不要再新增 SwiftUI 自绘 Markdown。
- 不在档位上的数值就近取档（如 3→2、5→4），确实需要新尺寸时先在 `DesignTokens.swift` 加具名令牌，再在组件里引用。组件内部可以起别名（如 `A2UIMetrics`），但取值必须来自 DS。
- **Mac 可滚动长列表统一用原生 `NSTableView` 承载，单元格托管轻量响应式 SwiftUI 行**（如侧栏统一表格 `SidebarTableController`、对话流 `TranscriptTableController`）：表格只观察行序列结构并做增量更新，行内容由各自单元格自行订阅，行高按行种类确定 / 缓存；`ScrollView + LazyVStack` 只用于短列表或不滚动的内容。

1. **品牌色克制，禁止全局 `.tint()` 污染聊天根视图**
   - 品牌色只通过 `BrandTheme` 的语义令牌使用，界面里不直接写颜色值；分三档（**T1 主操作 / T2 选中与身份 / 禁区**），品牌色出现的地方要么能点了推进任务（T1），要么表示「你选了它」（T2）。浅色变体用系统分级样式从 `accent` 派生（`quaternary` / `secondary`，与系统带色控件同一算法），不写死不透明度：
     - **T1 实心** `accent` / `onAccent`：用户消息气泡、发送按钮、内容内主按钮（统一用 `.brandProminentButtonStyle()`，禁止裸写 `.buttonStyle(.borderedProminent)` 与 `Color.accentColor`，`DesignTokenUsageTests` 守卫）、首字头像底色、选中外环、勾选/已授权等确认图标、光标、Markdown 链接；
     - **T2 浅色** `subtleTintFill`（`accent.quaternary`，与系统带色按钮底色一致）、`selectionTintFill`（浅色外观为 `quaternary`，深色外观为 `tertiary`，保证暗色下的辨识度）、`tabPillFill`（`DS.Surface.tabPillFill`）、前景 `accent`：选中（列表选项、设置页签、服务器图标格子）、激活（筛选 / 搜索 / 更多按钮）、Lead / 负责人身份标签（共享 `RoleBadge`：lead 用 `accent` + `subtleTintFill`，member 用 `.secondary` + `DS.Surface.infoBadgeFill`）、新动态提醒（`BotThreadBadge` 有动态时的高亮、会话切换器未读数与当前项勾选）；
     - `focusRing`（`accent.secondary`）：自绘控件（如问卷「其他」行）的聚焦描边；
     - **禁区（一律移出品牌色）**：① 运行状态（工作中 / 执行中 / 忙碌 / 阻塞 / 异常 / 空闲 / 离线）统一走 `DS.StatusColor`（`working` / `blocked` / `error` / `idle` / `offline`）；② 数量 / 信息类徽标（定时任务数、子代理数、多话题数默认态）用 `.secondary` + `DS.Surface.infoBadgeFill`；③ 制品类型图标与视频 / 网页 / 图片封面占位一律中性占位（`artifactCoverFill` / `infoBadgeFill` + `.secondary`）；④ 悬停态用 `DS.Surface.hoverFill`（中性 `.fill.quaternary`）；⑤ 大面积装饰填充（斑点只出现在「开始」场景，这条不变）。
   - 共享组件与跨端对齐：服务器图标选择格子统一用 `ServerIconTile`（选中 = `accent` 图标与文字 + `selectionTintFill`，**不加描边**；未选中 = 中性图标与文字 + 中性浅底）；身份标签统一用 `RoleBadge`；内容内主按钮统一用 `.brandProminentButtonStyle()`；引用跳转高亮双端统一为「框住内容块容器，用品牌浅底短闪并按 `DS.Motion.jumpFlash` / `jumpFlashDuration` 淡出」。
   - **系统控件的聚焦环 / 开关 / 默认按钮颜色由 App 强调色统一**：`AppBundle/Assets.xcassets` 的 `AccentColor`（Info.plist `NSAccentColorName`，`build-app.sh` 用 actool 编译）与 `BrandTheme.accent` 同值。输入框直接用系统 `.roundedBorder`，不要自绘聚焦环；开启键盘导航时所有可聚焦控件的系统焦点环也随之为品牌色。我们自己的内容内主操作按钮固定用 `.brandProminentButtonStyle()`（Mac 系统控件默认按钮仍尊重用户系统强调色）。
   - **严禁**对 `QuickEntryView` / `BotStandaloneView` 根视图加 `.tint(BrandTheme.accent)`，以免污染中性 Liquid Glass 控件；需要品牌色的控件单独使用上述令牌。
   - 梅花鹿品牌元素分三层，各管一件事，不随手添加：焦糖品牌色（鹿皮色）是主识别；鹿角是 Lulu 角色自带的，不作为 Lead 标记贴到其他头像上（Lead 身份由头像右下角仿 ⭐ 的金黄色圆角五角星标记，不用品牌色，与运行状态圆点共用同一位置：工作中 / 待处理时显示状态点，其余时候显示星标。头像与徽标只有一套实现：`BotAvatar(bot:size:status:)` / `BotAvatarStack(bots:avatarSize:rimColor:)` / `GroupAvatar(members:size:isBusy:)` 传状态即带徽标，徽标从头像上真镂空一圈；只有侧栏（徽标压在选中环上）与子 Agent 行（Agent 品牌图标）直接用 `.botStatusBadge`；`BotAvatarView.emojiScale(for:)` 已按尺寸自动对齐首页圆形背景与 emoji 的留白比例——小头像 `<= DS.Avatar.md` 取 `0.44`、大头像 `>= DS.Avatar.xl` 取 `0.56`、中间线性过渡，调用方禁止再散落手调 `emojiScale`；叠放头像一律复用 `BotAvatarStack`，分隔描边画在圆形底外侧，禁止给 `BotAvatar` 叠加 `.strokeBorder` 内缩吃掉圆形背景）；斑点（`FawnSpots`，呼应应用图标上的斑点：大小深浅不一、左右不对称的散落斑点，配淡焦糖光晕）只出现在没有内容的「开始」场景（首次启动引导页、空对话页），聊天记录、设置、浮层、菜单、卡片一律不加。
   - Lulu 形象（像素风侧脸小鹿：鹿角、耳朵、大眼、腮红、脖子，看向右；26×28 像素网格，逐格硬边绘制、不做插值与抗锯齿）唯一图形定义在 `FawnFacePainter.swift`，App 内 Lulu 角色头像（`LuluAvatar`，`Bot.luluAvatar` 标识，与其他 Bot 同尺寸的浅品牌色 `subtleTintFill` 圆底，焦糖鹿脖子底边落在圆底下沿；整只按底边略缩，鹿角不伸出头像位也不被裁，玻璃控件、群头像、位图里都同一画法）、应用图标（焦糖底白鹿配奶白斑点）与菜单栏模板图标（`MenuBarIcon`，@2x 一格一像素、@1x 手工简化，眼睛镂空）共用；`scripts/make-app-icon.sh` 编译 `scripts/app-icon/main.swift` 绘制图标并生成 `.icns`。
2. **Liquid Glass 控件隔离规范**
   - 底部输入框的 `+` 按钮（`addButton`）与输入胶囊（`field`）**禁止**放进同一个 `GlassEffectContainer`（否则鼠标悬停 `+` 会串扰输入框内发送按钮颜色）。
   - 主窗口与独立窗口统一使用系统不透明窗口底色（`DS.Surface.pageBackground` / `.windowBackground`），窗口主区的滚动边缘柔化统一用共享组件 `Sources/LuluBot/UI/EdgeFade.swift`：一份曲线 `EdgeFadeCurve.stops(...)`，AppKit `EdgeFadeView`（`CAGradientLayer`，`updateLayer()` 里按 `effectiveAppearance` 解析 `DS.Surface.pageBackgroundNSColor`，`hitTest` 恒返回 `nil`）与 SwiftUI `EdgeFadeOverlay` / `.edgeFade(_:height:)` 双端复用，羽化余量用 `WindowLayout.edgeFadeFeather`，较矮场景自动退化为按比例曲线。聊天区上下边缘由 `ConversationPaneController` 挂 `EdgeFadeView(edge: .top/.bottom)`，设置页挂 `.edgeFade(.top)`，后续 Mac 窗口主区直接一行复用；Sheet 内滚动视图使用系统 `.scrollEdgeEffectStyle(.soft, for: ...)`；主窗口不再挂 1pt 占位附属视图。侧栏 `SidebarScrollView` 与对话区 `TranscriptScrollView` 共享 `ScrollPocketSuppressingScrollView`，隐藏分栏控制器自动注入的系统 `NSScrollPocket` / `BackdropView`，避免双层叠加或硬边。
   - **私有类名依赖清单**（系统大版本升级时逐项回归）：
     - `Sources/LuluBot/UI/EdgeFade.swift`（`ScrollPocketSuppressingScrollView`，由 `SidebarScrollView` 与 `TranscriptScrollView` 共用）：匹配直接子视图类名 `NSScrollPocket` / `BackdropView` 并隐藏，防止系统滚动口袋与自绘边缘渐隐叠加；若系统改名，最坏退化为双层渐隐。
     - `Sources/LuluBotDesign/NativeContextMenu.swift`（`hostView(startingAt:)`）：按类名包含 `HostingView` 定位 iOS SwiftUI 宿主视图以挂载原生上下文菜单；若系统改名，回退至 `view.superview`。
   - 需要伸出玻璃控件、叠在玻璃之上的装饰必须画在 `GlassEffectContainer` **之外**：容器内的内容会被合成进玻璃而被盖住，按下时还会被裁切。离屏截图画不出玻璃，这类效果必须真机验收。
   - 输入胶囊 `field` 使用交互玻璃 `.glassEffect(.regular.interactive(), in: ...)`：点击有按下放大反馈（同「信息」App 输入框），已真机验收悬停、聚焦均无玻璃折射色漂移。
   - 单行输入胶囊高度固定 `WindowLayout.controlHeight`（`36pt`），圆角 `DS.Radius.bubble`（`18pt`），内部发送按钮 `26pt`、上下右边距 `5pt`（`13 + 5 = 18` 严格同心）；`NSTextView.textContainerInset = .zero` 并动态计算垂直内边距确保单行严格垂直居中。
3. **自绘浮动浮层（仅 `@` 提及）**
   - 仅 `@` 提及面板保留自绘浮动浮层，统一采用 `DS.Popover.*` 同心圆角（`16pt` 外框 / `6pt` 内边距 / `10pt` 行圆角）与 `.popoverRowSurface(...)`；新建 Bot、`⌘K` 更多、`+` 添加等菜单一律改用原生 `NSMenu`（见第 3 节第 6 条），不套用浮动菜单样式。
4. **Quick Look 预览与 `NSTextView` 响应链**
   - 本地文件预览统一走 `QuickLookPresenter.shared.preview(url:)`（macOS 官方 `QLPreviewPanel`）。
   - `ComposerNSTextView.acceptsPreviewPanelControl(_:)` **必须返回 `false`**，防止输入框劫持 `QLPreviewPanel` 控制权导致预览空白。
5. **窗口 Space、置顶与滚动位置契约**
   - 主窗口为标准原生应用窗口（`MainChatWindow: NSWindow`，`collectionBehavior = [.managed, .fullScreenPrimary]`，支持系统全屏，不带 `.fullScreenAuxiliary` 与 `.nonactivatingPanel`，不响应 Esc 关闭），不允许叠在其他应用的全屏 Space 上方，从全屏唤起时由系统切回桌面 Space；Bot 独立窗口与项目独立窗口使用 `FloatingPanel: NSPanel`，支持在全屏 Space 上打开（未置顶 `[.moveToActiveSpace, .managed, .fullScreenAuxiliary]`，置顶 `[.canJoinAllSpaces, .managed, .fullScreenAuxiliary]`）。菜单栏图标由内置独立 `.accessory` Helper（`Contents/Helpers/LuluBotMenuBar.app`，`LSUIElement = true`）通过 `MenuBarIPC` 托管，确保主窗口进程序坞的同时，在任意全屏 Space 下菜单栏都能稳定显示与展开。
   - 窗口 frame 通过 `NSWindow.setFrameAutosaveName` 持久化；独立窗口置顶状态与上次选中 Bot 持久化在 `UserDefaults`。
   - 窗口只能从标题栏或工具栏拖动，不开启 `isMovableByWindowBackground`（铺满标题栏区域的 SwiftUI 背景须加 `.allowsHitTesting(false)`，禁止叠加 `WindowDragGesture` 遮挡 AppKit 原生标题栏拖动区域）。
   - 对话流 Mac 端由 `TranscriptTableController`（`NSTableView`）承载，与 iOS `ChatTranscriptCollectionController` 同构：回复正文用两端共用的原生 `TranscriptMarkdownView`（Lakr233/MarkdownView），用户气泡正文用同一层 Litext 标签的 `TranscriptInlineTextView`（内联胶囊是 `InlinePillAttachment`，与输入框共用 `InlinePillRenderer` 度量与绘制，只占正文字面高度、不撑高行），其余行用 `NSHostingView` 托管 `LuluBotDesign` 共用行视图；行高**显示前精确算出**（Mac 按行测量缓存，iOS `ChatTranscriptRowHeights` + `UICollectionViewFlowLayout`，不用自适应估高，否则首次贴底与翻看历史会跳动），托管行实际高度变化时上报修正（贴底跟底、翻看历史保持视口）；行内容变化时**就地重配单元格**（对应 iOS `reconfigureItems`，不要 `reloadData(forRowIndexes:)`，否则行内 SwiftUI 状态与过渡丢失），仅用户展开 / 收起长消息时行高带动画且被点的行留在原地；单元格按自身宽度经 `TranscriptColumn` 推出居中阅读列，窗口缩放自动跟随。首次进入贴底，发送/重试时平滑滚底；收到回复时按 `ReplyScrollPolicy` 判定。主窗口共享一个滚动视图，切会话只换 `documentView`，`ConversationMountPool` 保活最近 10 张表格（每张约 5 MB，保留滚动位置、切换零延迟）。
   - **窗口外壳（`ChatShell`）**：窗口内容是 `NSSplitViewController`（侧栏一项、对话区一项，不再挂载系统滚动边缘虚化的占位附属视图，对话面板自绘的 `EdgeFadeView` 渐隐层随面板一起隐藏 / 显示，`TranscriptScrollView` 隐藏系统自动注入的滚动口袋），侧栏、顶栏、输入框、回到底部按钮各是一块 SwiftUI 宿主，**用约束贴住对话区，不手算 frame**。宿主视图默认会让出标题栏与窗口圆角安全区，自己按 DS 边距摆放的宿主要设 `safeAreaRegions = []`。
   - **伸出宿主边界的浮层**统一用 `.anchoredPanel`（附着在主窗口上的不抢焦点子窗口），按窗口可用区域给尺寸建议；浮层修饰符**不能挂在 `GlassEffectContainer` 里面**（容器会把浮层的玻璃收走画回主窗口）。不跨宿主透传整套 `EnvironmentValues`。
6. **文案与图标一致性**
   - 按钮和菜单项文案**不加省略号 `…`**（仅进行中状态如「正在编码…」与超长摘要截断保留 `…`）。
   - 系统权限列表使用共享 `PermissionRowLabel`（`24×24` 居中容器、`16pt` 统一字号），保持视觉等大与标题严格左对齐。
   - 通知属于 LuluBot 应用级原生能力（`AppNotificationService`），权限统一收口在「系统权限」，不向 Bot MCP 暴露 `system_notify`。
7. **快捷键（固定最大公约数，不开放自定义；解析与作用域统一收口在 `KeyboardShortcutMatcher`）**
   - 新建家族：`⌘N` 新建会话（项目入口为当前项目新建草稿；项目独立窗口 `⌘1–9` 按序号切换会话）；`⌥⌘N` 开启新话题（仅单聊主会话）；`⇧⌘N` 新建项目（主窗口对话 / 项目空态 / 制品三入口，与侧栏项目 `+` 同源）；`⌃⌘N` 新建 Bot（主窗口三入口，与侧栏对话 `+` 同源）。
   - 当前会话：`⌥⌘O` 在新窗口 / 主窗口中打开；`⌥⌘T` 打开会话终端（安装了 Rex 时用 Rex，否则系统终端，失败回退终端）；`⌥⌘P` 独立窗口置于最前 / 取消置顶；`⌘K` 更多菜单；`⌘U` 添加菜单；`⌘L` 聚焦输入框；`⌘.` 停止当前回复；`⌥⌘D` 完成当前项目会话（活跃项目内非主会话、非草稿、开放状态）；`⌘I` 打开 / 关闭 Bot 详情；`⇧⌘R` 重命名当前非主会话。
   - 窗口与通用：`⌘/` 快捷键一览；`⌘,` 应用设置（设置页 `⌘1–4` 切换通用 / Agent / 能力 / 集成）；`⌘W` 关闭当前窗口；`⌘Q` 收起窗口回菜单栏；`⌘1–3` 主窗口切换对话 / 项目 / 制品；`⌘F` 聚焦侧栏搜索；`⌃Tab` / `⌃⇧Tab` / `⌘⇧[` / `⌘⇧]` 切换对话或会话（主窗口与项目窗口通用）；`⌃⌘F` 全屏；`⌘+` / `⌘-` / `⌘0` 调整对话字号；`⌘R` 仅网页制品预览窗刷新网页。
   - 作用域收口：`AppShortcutScope` 区分 `mainChat` / `mainProjectsEmpty` / `mainArtifacts` / `standaloneBot` / `standaloneProject` / `artifactWeb` / `settings` / `other`；主窗口非对话页只保留导航、搜索、新建项目 / Bot 与窗口通用快捷键，独立窗口只保留当前会话可用动作；`AppMainMenu` 菜单项与按键共用同一执行入口。
8. **交互状态规范（悬停 / 按下 / 禁用 / 焦点 / 选中）**
   - 悬停浅底：整行 / 胶囊 / 标签 / 头像 / 侧栏行统一 `DS.Surface.hoverFill`（`.fill.quaternary` 中性浅灰，与侧栏悬停统一，深浅色自适应），过渡 `DS.Motion.hover`（0.12s 淡入淡出）；图标按钮同系统用中性 `DS.Surface.iconHoverFill`（`.fill.tertiary`），即时出现不做淡入。只在 SwiftUI 里用，不要转成 `CGColor` 塞进 CALayer。共享入口在 `DesignModifiers.swift`，新增可点击元素按类套用，禁止内联 `@State isHovering` 重写。
   - 通用：按下、禁用沿用 `.buttonStyle(.plain)` / 系统样式自带表现（禁用时不显示悬停）；键盘焦点用系统焦点环（品牌色，见第 1 条）；光标保持箭头，只有链接类用链接光标（SwiftUI 用 `.pointerStyle(.link)`；气泡里可打开的微胶囊是原生 `InlinePillView`，用 cursor rect）。

   | 类别 | 示例 | 悬停 | 选中 | 共享入口 |
   | --- | --- | --- | --- | --- |
   | 图标按钮 | 侧栏快捷键 / 设置、卡片与面板的终端 / 停止 / 拷贝、文件卡片「在访达中显示」、Bot 信息浮层的编辑 / 完成 / 定时任务操作、子 Agent 行操作、回复悬停栏「查看过程」、重试 | 圆形中性灰底（即时）+ 前景 secondary→primary（标签显式前景色优先）；标签须有固定方形热区，行内小图标统一 `DS.Control.smallIconButtonSize`（22pt），侧栏、卡片等大场景 24–36pt | — | `.hoverIconButton()` |
   | 文字按钮 / 行内小图标 | 「查看终端内容」、「不回答」、代码块复制、嵌在输入框内的小图标（显示密码、快捷键槽位清除）、弹窗关闭 | 只提亮前景 secondary→primary，不加底 | — | `.hoverTextButton()` |
   | 可点击整行 / 胶囊 / 标签 / 头像 | 问卷选项行（`DS.Radius.sm`）、引导页 Agent 行、设置分页标签（`Capsule`）、Bot 间消息胶囊、「加载更早消息」、侧栏 Bot 头像与项目 / 会话行（`Circle` / 胶囊） | 按元素自身形状铺中性浅灰底（`DS.Surface.hoverFill`），不改前景 | 选中用各自既有样式（`selectionTintFill` / `tabPillFill` / 品牌色外环），选中时不叠加悬停底 | `.hoverRow(in:isSelected:)` |
   | 自绘浮动浮层行（`@` 提及） | `@` 菜单 | 悬停即移动高亮（与键盘选中同一态） | 中性浅灰 `DS.Surface.menuHighlightFill` | `.popoverRowSurface(isSelected:)` |
   | Liquid Glass 按钮 | 侧栏 `+`、输入框 `+` / 停止、顶栏返回 / 权限警示 / 会话·更多、独立窗口顶栏置顶 / 更多（玻璃胶囊内）、回到底部 | 玻璃按钮（含放在玻璃胶囊 / 容器里的按钮）不加自绘悬停，只用 `.glassEffect(.regular.interactive())` 的按下反馈 | — | — |
   | 输入胶囊 | 底部输入框 `field` | 交互玻璃（见第 2 条），按下放大反馈，不加自绘悬停；聚焦只由文字光标体现 | — | — |
   | 媒体 / 文件卡片 | 图片、视频、文件、音频卡片 | 描边 `DS.Stroke.hoverBorder`，按需浮现操作图标 | — | `.hairlineBorder(color:)` |
   | 链接 | 已发送气泡里的附件 / 链接微胶囊 | 底色加深 + 链接光标 | — | `InlinePillActions`（原生 `InlinePillView` 执行） |
   | 系统控件 | 默认 / bordered 按钮、`Menu`、`Toggle`、`Picker`、菜单栏菜单 | 系统自带，不改 | 系统自带 | — |

9. **iOS 独立页面（对话列表、服务器设置）以 Apple 自家 App 为准，不自创样式**
   - **先找参照再动手**：对话列表对照「信息」，状态提示对照「邮件」，设置对照「设置」。系统已有的控件和写法直接用，不自己拼一个「差不多」的。改完在模拟器截图，和参照 App 并排对比。
   - **颜色**：
     - 根视图禁止 `.tint(BrandTheme.accent)`；
     - 工具栏按钮、输入框「+」等中性玻璃按钮一律用主前景色。`Menu` 的标签会被 App 强调色染成品牌色，要显式加 `.tint(.primary)`；
     - 品牌色只用在发送按钮、用户气泡、卡片主按钮这类主操作上。
     - `Button` 里的 `.primary` / `.secondary` 是相对按钮前景（即品牌色）的分级，要中性色必须显式写 `Color.primary` / `Color.secondary`；中性的带框按钮用系统 `.bordered` + `.tint(.gray)`，文字 `Color.primary`，深浅色自动适配。
   - **图标**：按含义选 SF Symbol，不借用其他 App 的语义。新建用 `plus`，不用 `square.and.pencil`（那是「写新消息」）。工具栏里几个按钮用 `ToolbarSpacer` 分开，各自是独立的圆形玻璃按钮。
   - **对话列表**（同「信息」）：
     - `.listStyle(.plain)` 通栏 `DS.Surface.pageBackground` 底色（行同步 `.listRowBackground`，与画布无缝一体），第一行上方不画分隔线；
     - 行内依次是头像（`DS.Avatar.xl`，垂直居中）、加粗的名称，右上角放最近时间（`ChatTimeFormat.listStamp`）和小箭头（隐藏系统的 `NavigationLink` 箭头）；
     - 下方是**一行**灰色预览，超出截断。
   - **状态与异常**：
     - 连接状态画在首页顶栏右侧的服务器按钮上（服务器图标用固定 24pt 画布，右下角按状态显示圆点角标：已连接绿色、连接中灰色、断开橙色、被拒绝红色，切换时不抖动），不用 `navigationSubtitle`；还没拿到首份快照时在中间显示 `ContentUnavailableView` 空状态（连接中只写「正在连接」与地址，不放图标和转圈；断开 / 被拒绝时给「服务器设置」入口）；同一台 server 重连走 `EngineClient.reconnect()` 按事件位置补发，列表不清空、不闪加载；
     - **禁止**把状态、错误伪装成列表行塞进内容区，也不额外加横幅；
     - 一次性的操作结果用顶部 toast；
     - 需要用户处理的问题，放在对应设置页里说明。
   - **确认框**：二次确认（删除、设为 Lead、切换 Agent 等）一律用居中的 `.alert`（标题提问 + `message` 一句话说明后果 + 确认按钮 + `role: .cancel` 的「取消」，删除类确认按钮用 `role: .destructive`），禁止用 `confirmationDialog`（iOS 26 会变成贴着触发控件的气泡，遮挡内容）。
   - **标题**：首页使用系统标准导航栏：左侧标题（对话 Tab 为 App 名、项目 Tab 为「项目」、制品 Tab 为「制品」，左对齐、28pt 加粗，系统 Title 1 档）、右侧从左到右为独立「+」新建按钮与「服务器 + 筛选」按钮组（服务器在左、筛选在右，共享同一玻璃背景；筛选仅多服务器时显示，菜单含「全部」与每台服务器，筛选后对话列表、项目列表与搜索只作用于所选服务器）；对话 Tab 的「+」只列新建 Bot，项目 Tab 的「+」只新建项目（单选服务器直接弹出表单，多服未筛选时菜单选服务器）；二级页面使用系统内联导航栏。单聊聊天页顶栏右侧仅保留单个「更多」按钮，中间为 Liquid Glass 胶囊会话标题（左侧头像 + 两行：非主会话上行会话标题、下行 Bot 名与 Agent / 模型摘要；主会话上行 Bot 名、Agent 与徽标，下行模型摘要；短标题胶囊紧凑居中，长标题在左右按钮间截断并保留舒适呼吸间距），短按打开 Bot 详情、长按弹出会话列表；单聊「更多」菜单按会话类型与状态分段展示：主会话含「开启新话题」，非主会话在允许重命名时含「重命名」，启用 Rex 时含「用 Rex 打开」，不再提供会话列表入口（会话列表仍可长按顶栏标题打开）；项目会话聊天页顶栏与单聊同构：右侧只有单个「更多」按钮（主会话含「开启新话题」，非主会话可「重命名」，启用 Rex 时含「用 Rex 打开」，活跃项目内非默认开放非草稿会话含「完成」），中间同样是 Liquid Glass 胶囊会话标题，短按打开 Bot 详情；不提供会话列表（项目会话在项目主页管理），不再有项目胶囊、成员长按、「新建会话」（`plus.bubble`）或项目进展菜单；项目主页顶栏才是项目入口：iOS 顶栏中部直接展示项目名（无外层胶囊，原生 `navigationItem.titleView` 承载，点击打开项目信息 sheet），活跃项目右侧仅保留单个独立圆形玻璃「新建会话」（`plus`）按钮，归档项目右侧不放按钮；项目主页列表为通栏 `DS.Surface.pageBackground` 底色的 `.plain`（首行隐藏顶部线、分隔线对齐正文），行使用 `DS.Avatar.xl` 大头像与标题 `.headline` / 时间 `.subheadline` / 次行 `.subheadline`（「等你确认」橙色突出），「完成 / 重新打开」操作使用中性样式（`checkmark`）。
   - **导航与预挂载边界（`ConversationNavigationHost`）**：
     - **项目区导航结构**：点项目列表行、搜索命中项目、归档项目行与新建项目完成后都进入独立项目主页 `ProjectHomePage`（导航栈 `[根页, ProjectHomePage]`，标题 = 项目名，`hidesBottomBarWhenPushed = true`，归档项目只读并显示只读提示）；点会话行才进入 `ChatViewController`（`[根页, ProjectHomePage, ChatViewController]`），聊天页左上角 `‹` 返回项目主页；项目主页点 `+` 进入本地懒创建草稿聊天页（不调用服务端，不留空会话），首条消息发送时才 `createThread` 并用真实会话聊天页替换栈顶草稿页，未发送返回直接丢弃；项目主页只展示开放会话（不再显示「已完成」分组）；切换会话（`replaceTopConversation`）只替换栈顶，不得踢出项目主页；项目消息不再写入 `recordVisitedThread` 或任何续聊落点；
     - 首页底部使用 iOS 26 原生 `UITabBarController`：内容 Tab「对话」（`bubble.left.and.bubble.right`）、「项目」（`folder`）与「制品」（`square.grid.2x2`）各持有一个 `UINavigationController`，另有独立 `UISearchTab` 原生搜索角色（搜索对话、消息、项目与制品）；「制品」Tab 由 `ArtifactsViewController` 承接，不挂底部工具栏、顶栏右上角不显示服务器状态按钮（仅保留筛选菜单，类型筛选与多服服务器筛选合并并共享 `HomeFilterState`）；push `ChatViewController` 时设置 `hidesBottomBarWhenPushed = true` 隐藏底部 Tab Bar；Bot 详情以 `.pageSheet` 弹出（挂在当前 `UINavigationController` 上，包 `NavigationStack`，左上角「设为总管」星标仅非总管显示、右上角系统关闭按钮；删除 Bot 后收起 Sheet 并让对应聊天页退回上一层）；
     - `BotListView` / `ChatViewController` 托管在原生 `UINavigationController` 中，二级 push 经回调交由 `ConversationNavigationHost` 执行 `pushViewController`（不要写 `.navigationDestination`；`.sheet` 不受影响）；
     - 导航栏默认配置（`largeTitleDisplayMode`、`tintColor = .label`）及 `RootView` 新增的自定义 `Environment` 需在 `ConversationNavigationHost` 显式透传（不要在子 `UIHostingController` 重复套 `OneStepSmallerType`）；导航栏尚未完成布局时预热宿主的顶部安全区按状态栏高度 + 导航栏标准高度计算；
     - 空闲预热会把 `ChatViewController` 短暂挂进窗口底层 `stagingView` 排版后卸下并隐藏（避免 Liquid Glass 后台合成），`ChatViewController` 生命周期钩子可能在预热期触发——仅用户进入页面才该执行的副作用（如标记已读、自动弹键盘）应挂在 `pushConversation` 而非预热加载路径。
   - **服务器设置**（对照「设置 › 蓝牙」，Mac「服务」页同结构）：
     - Tailscale 一个分组：节点卡片（状态标题 + 第二行域名，`lineLimit(1)` + `minimumScaleFactor` 保证显示全），登录 / 退出登录放卡片右侧，连接详情行跟在同一分组；内置 Tailscale 一直开启，不给开关，不放复制按钮；
     - 服务端列表：每行标题是完整 tailnet 地址（系统文字色），第二行是「系统 · 地址 · 直连 / 经某中继」；当前那台右侧用一个实心图标同时表示选中与连接状态（绿勾已连接、转圈连接中、橙色感叹号重连中、红色感叹号被拒绝且第二行写原因），不再另写状态文字，也不把状态做成单独的行；
     - 查找手动触发：分组标题右侧放灰色刷新图标（`.borderless`），查找中换成小号转圈；进入页面、回到前台都不自动查找，只在从未选过服务端时自动找一次。
   - **说明文字**（分组脚注、确认框）：一句话写清结果或下一步，不解释实现细节（VPN、HTTPS、节点机制）；中英文意思一致、长度相当。
   - **列表左右滑（Swipe Actions）**：抽屉按钮一律纯文字 `Button(L(...))`，禁止带图标（`Label` / `systemImage:` / `Image`）；背景色唯一取自 `DS.SwipeAction`（主操作 `primary` 品牌焦糖、状态切换 `toggle` 靛蓝、中性操作 `neutral` 灰），破坏性删除走系统 `Button(..., role: .destructive)`，不另写红色 tint（`DesignTokenUsageTests` 守卫）。

10. **项目信息架构（Mac 与 iOS 同构，对齐 Claude Projects）**
   - 项目主页只平铺本项目全部未关闭且有消息的会话（不按成员分组，排除后台会话，不再展示底部「已完成」分组），排序「等你确认 > 工作中 > 最近活跃」；行展示成员大头像（状态点随实时状态）+ 标题 + 相对时间 + 具体会话实时动态（阻塞消息 / 卡片标题、工具活动、自报状态、前台命令、思考中）或最新回复摘要 + 未读数，只有跨 Bot 派单会话在第二行保留 `<派单方> → <成员>：` 前缀（普通会话、定时任务、自己派单与本地草稿不显示前缀）；项目列表行只展示项目级汇总信息（负责人、成员数、开放会话与运行态计数），不展示具体单个会话动态；点击会话回调 `onOpenThread` 进入对应会话聊天页；空项目用原生 `ContentUnavailableView`；列表遵循原生分组样式，不自绘厚框阴影，项目相关界面绝不出现「卡片」二字，菜单一律 `nativeContextActions` + `MenuModel`。
   - 项目会话聊天页与单聊完全一致，不出现项目胶囊、项目进展、成员菜单与项目专属按钮；项目信息统一由项目主页顶栏项目标题 / `i` 打开的 `ProjectInfoView` 承接（只展示项目信息、成员、项目定时任务、添加成员与归档），成员行只展示头像、名称、角色徽标、设为负责人（仅活跃项目的非负责人成员，带确认弹窗）与移除按钮，角色文案保持「负责人 / 成员 / 添加成员」；旧「项目进展」独立页、成员与会话 sheet、项目顶栏胶囊与卡片入口已彻底删除，协议在 v13 中移除卡片模型与字段。
   - Mac 主区目的地由 `MainDestination` 枚举（`conversation` / `artifacts` / `projectsEmpty`）统一驱动，Mac 不设独立项目主页（iOS 项目区导航仍为项目列表 → 项目主页 `ProjectHomePage` → 聊天页）：侧栏项目为可折叠会话树，项目行单击展开 / 折叠（不响应双击，独立窗统一走右键菜单；通知 / 顶栏「在新窗口中打开」/ 快捷键打开项目会话的独立窗口一律走项目独立两栏窗口，不再开无侧栏聊天独立窗），行尾 `+` 新建草稿会话、`info.circle` 弹出 `ProjectInfoView`，右键菜单含新建会话 / 项目信息 / 在新窗口中打开，项目下直接平铺 `projectWindowRows` 会话子行（与项目独立窗口共用 `ProjectWindowThreadRow` 与 `ProjectThreadRowMenu`）；选定项目暂无会话或没有任何项目时右侧显示原生空态；侧栏底部「制品」按钮进入主区 `ArtifactsMacView`；侧栏项目名旁橙点表示「有等你确认的会话」；最小窗口尺寸（主窗与项目独立窗 720×480、Bot 独立窗 440×400、设置窗 520×480）下不截断错位；聊天页顶栏中部为 Liquid Glass 胶囊会话标题（与两侧按钮同在共享 `GlassEffectContainer`，三栏 `DS.Spacing.xl` 间距、中间 `.layoutPriority(1)`、两侧 `.fixedSize()`，点击打开 Bot 详情、右键保留窗口与终端入口，玻璃按钮不加自绘悬停），与右侧权限警告 + 会话 / 更多玻璃按钮（主窗口只有单个「更多」时为正圆玻璃按钮）在最小窗宽（主窗 / 项目独立窗 720pt、Bot 独立窗 440pt）下不重叠。
   - 懒创建草稿、发消息前自动 `reopenThread`、已关闭分页缓存与项目主页行派生全部在 `LuluBotClient`（`EngineSession.beginProjectDraft` / `submitDraft` / `reopenThread` / `loadClosedThreads`、`ProjectMirror.projectHomeRows`），两端只做导航与视图适配，不重复实现。

---

## 3. 运行时与架构硬性红线

1. **进程解耦与崩溃恢复（`herdr-core`）**
   - 所有 Bot（`bot-*`）与编码子 Agent（`sub-*`）均托管在独立常驻守护进程 `herdr-core`（`HC_SESSION=lulubot`）中，`LuluBot` 主进程崩溃、强杀或升级重编不中断任何终端。
   - 业务编排在常驻进程 `lulubot server`（单 Go 二进制 `Contents/Helpers/lulubot`，开发态兼容 `LULUBOT_SERVER_BIN` 或同级构建目录）中：App 连不上 `server.sock` 时以独立会话拉起 `Contents/Helpers/lulubot server`（App 崩溃、强杀不影响任务推进、IM 与定时任务），握手发现构建标识不一致时请旧 server 自行退出（`stopServer`，不动 herdr-core）再拉起新版本；server 输出写入 `~/.lulubot/logs/server.log`。
   - 多服务器模式（设置 › 服务器）：Mac 始终包含本机服务器（`ServerIdentifier.local`，连 unix socket，负责拉起 / 升级本机 `lulubot server` 与提供 Mac 系统能力 `mac.system`），可添加 / 编辑 / 删除远程服务器（`[ServerProfile]` 持久化在 `UserDefaults` 的 `LuluBotServerProfiles`，移除时级联清理 `SnapshotCache` 与 `RemoteFiles` 缓存）。远程 server 不由本机拉起 / 替换 / 关闭，「退出 Lulu Bot」只断开连接；每台连接独立持有 `RemoteFiles`，server 上的文件（图片、附件、头像）按需下载到 `~/Library/Caches/LuluBot/remote/<地址>/` 后再预览 / 打开，发送前截图与附件先上传到 server 的 `~/.lulubot/uploads/`（每次 server 启动清空，落盘时拷进 inbox）；远程连接在终端 / Rex 中 attach 与访达定位工作区不可用，存在感与 Bark 抑制按连接精确上报。
   - 两级退出：⌘Q、程序坞「退出」只退出主应用——收起所有窗口、离开程序坞、回到菜单栏常驻（`applicationShouldTerminate` 返回取消），server 与 herdr-core 中的 Bot 继续运行；菜单栏「退出 Lulu Bot」（`quitCompletely`）先请 server `shutdown`（停 IM、定时任务并 `hc server stop`）并等它应答，再退出 App。打开主窗口或设置时切换为常规应用（出现在程序坞并激活），Bot 独立窗口不进程序坞，点程序坞图标且无可见窗口时打开主窗口。
   - `BotEngine.start()` 与事件流重连必须立即执行全量 `refreshBotStates()`、`refreshSubagents()`（`refreshBotStates()` 同时判定进行中任务是否结束）。
   - server 是 `~/.lulubot` 的唯一写者：Bot 工具（reply / post / 卡片 / 定时任务 / 子 Agent）与钩子都经 socket 在 server 内执行，写入后经 `BotStore.onChange` 刷新并推给 App；进程间不再用 `DistributedNotificationCenter`（只剩 App 与菜单栏 Helper 之间的界面通道）。Mac 系统能力（日历、提醒事项、备忘录、快捷指令、剪贴板、打开应用）由 server 以 `invoke` 帧转给最近连上的 App 执行，App 不在线时立即报错。
   - `~/.lulubot` 目录布局（路径只在 Go `server/internal/store` 与客户端 `BotStore` 推导）：`state/` 以单库 SQLite WAL `lulubot.db`（`-wal` / `-shm` 同目录）存放全部业务实体与持久状态，`state/schema.json` 仅保留 `{"version":3,"storage":"sqlite"}` 迁移标记；`config/` 低频配置（`server.json` 仅存 ServerSettings 的远程访问与 Bark 开关、`agents.json`、`mcps.json`、非 macOS 密钥文件 `secrets.json` 权限 `0600`），`backups/` 仅存放运维备份（旧 JSON 升级前由一次性脚本备份到数据目录旁的 `<home>.pre-sqlite-<时间戳>/`，二进制不再自动导入或迁移），`memory/` 记忆库（`memory.db`）与 ai-memory 独立 HOME（`home/`），`run/` socket、单实例进程锁 `server.sock.lock`（server 启动必须先拿锁再 `store.Open`；旧 JSON 数据不会被自动迁移，须停机后运行一次性脚本 `python3 scripts/oneoff/migrate_json_to_sqlite.py`）与 MCP 令牌（Bot 实时活动仅存于引擎内存，不建 `activity/` 目录也不落盘），`logs/` 日志；`bots/`（含跨 Bot 共享协作目录 `bots/shared/`）、`artifacts/`（统一制品库；启动时若仅存在旧版制品目录会自动原子改名，两目录并存拒绝启动）、`avatars/`、`group-messages/`、`groups/`、`shared/`（仅保留 `shared/skills/`）、`tailnet/` 等数据目录在根下；各会话 / 协作目录内的 `board.jsonl` 只是由 server 单发布者从 `board_events` 串行同步的派生副本。新增文件按这个分类放，不要直接放在根目录。
   - **服务端设置与客户端偏好分离**：线协议中的 `ServerSettings` 含 `enableRemoteAccess`、`barkPushEnabled`、DeepSeek/Magpie 两个扩展单元（`deepseekEnabled` / `deepseekBaseURL`、`magpieEnabled` / `magpieBaseURL`）与语音转文字提供商选择 `speechToTextProvider`（`deepseek` / `magpie`）（`config/server.json`，RPC `updateServerSettings` / 事件 `serverSettings`）；Mac 设置 → 集成为各扩展配置单元，通用设置只保留语音转文字提供商下拉；新建 Bot 默认仅启用记忆、协作与交互卡片（启用白名单），其余可选内置能力默认关闭，由用户在 Bot 详情中手动开启；内置能力展示顺序为记忆、协作、交互卡片、生成制品（`artifacts`）、定时任务、子代理、苹果服务、搜索（`board_post` / `board_snapshot` 归入始终开启的 `core` 工具组而非「协作」，关闭「协作」的项目成员仍可读写看板）；启用 Magpie 扩展后 Bot 内置能力增加搜索开关（持久化 rawValue 为 `magpieSearch`），「生成制品」组内的生图 / 生视频工具（`artifact_image_generate` / `artifact_video_generate` / `artifact_generation_wait`）仅在服务端启用 Magpie 扩展时提供；旧图片制品 / 视频制品工具组名（`artifactImage` / `artifactVideo` 及更早的 `magpieImage` / `magpieVideo`）由 SQLite schema v2 / v4 一次性迁移剥离，`artifacts` 保持 fail-closed。由 LuluBot 自身 MCP 工具（`artifact_publish` / `artifact_image_generate` / `artifact_video_generate` / `artifact_generation_wait` / `artifact_list` / `artifact_read` / `artifact_delete` 与经 provider 调用 Magpie 的 `web_search` / `web_fetch`）提供制品能力，生成媒体统一写入 `<LULUBOT_HOME>/artifacts/` 制品库并生成 `meta.json`；语言、字号、快捷键、划词与 Mac 系统能力开关等全部是客户端本地偏好 `ClientPreferences`（各端 `UserDefaults` 单 key `LuluBotClientPreferences`，不走服务端协议）。密钥（`DEEPSEEK_API_KEY`、`MAGPIE_API_KEY`、`BARK_PUSH_URL`、`BARK_ENCRYPTION_KEY`）统一经 `server/internal/secrets`：环境变量优先，其次 macOS 钥匙串或 `config/secrets.json`，对外 `secretStatus` 永不返回明文。
   - 业务编排只写在 `BotEngine`，`AppState` 不直接改业务状态；`BotEngine` 不依赖 AppKit / SwiftUI。
   - `HerdrCoreRuntime` 的所有 `async` 查询/读取方法必须使用 `ProcessRunner.runAsync`，禁止在 `@MainActor` 调用路径中同步阻塞。
   - App 升级后 herdr 里的会话不会自己重启（会话里注入的 `lulubot mcp serve` 仍是旧二进制）：终端启动时打上 `lulubot_build` 标签（`adapter.Helpers.BuildID`），投递前发现标签不一致且 Agent 空闲时，以恢复会话方式换成新版本；忙时先沿用。持久化模型新增字段一律可缺省解码，保证新旧版本混跑时互相读得懂。
   - 空闲回收：单聊主会话上报空闲满 `IdleReclaim.idleSeconds`（60 分钟）且没有进行中任务、子代理、正在执行或时限内要触发的主会话定时任务时，server 随定时任务循环（每 `IdleReclaim.checkIntervalSeconds` 检查一次）结束其终端（`hc kill` + `rm`），不动会话 id 与 `hasConversation`，下次投递按会话 id 恢复；独立定时任务会话（一个任务一条，`<Bot 终端名>-<任务 id>`）按同样时限回收（下次触发也须在时限之后，高频任务因此常驻），保留会话记录以便恢复；独立会话每跑满 `sessionRotateRuns`（默认 30）轮换新会话；群会话不在此回收。herdr 不提供终端是否被 attach，在终端 / Rex 中打开着也会被回收。
2. **任务与回复机制**
   - **一个任务一个回复**：一条用户消息 + 回复前的补充（插话，`followUps`，沿用同一 task_id 投递并标「补充」）+ Agent 的一次 `reply`。用户发起、尚未回复的任务进行中再发消息一律并入该任务；其他 Bot 的 `bot_message_send` 始终独立成任务。同一任务再次 `reply` 正常返回「已回复过」，不覆盖。
   - **Bot 间消息**：其他 Bot 的请求与转交回来的回复都记录 `senderBotId`，对话里显示为居中的单行胶囊（点按浮层看全文），正文不再加「来自」前缀；回传给其他 Bot 的回复只在发起方显示，不在自己的对话里重复；回传后的更正 / 补充对同一任务再次 `reply`，作为补充回答转交给发起方（用户任务再次 reply 仍是「已回复过」）。全程由 Agent 自行处理，不需要人介入。
   - 过程不走回复：任务进行中 App 把 Agent 的实时动作（钩子上报的工具动作、herdr 前台命令）记为 `steps`。对话流里不再渲染过程行；有 steps 的回复在 Mac 悬停操作栏显示「查看过程」图标按钮，iOS 在回复长按菜单里显示「查看过程」，两端都经 `.transcriptDetail` 打开同一份过程详情。消息类工具按「是否结束任务」二分：`reply` 交付结论并结束任务，`post` 是不结束任何任务的消息。Agent 可在关键节点调用带 `task_id` 的 `post` 发过程说明（`postReplies`）：原样显示为一条普通回复，不结束任务（思考态照常）、不通知、不转交发起方；其他 Bot 发来的请求不要调用（工具描述与指令模板均已说明；误调用也不记录，返回提示）；任务已回复或已停止后调用返回错误。
   - Bot 主动消息：不带 `task_id` 的 `post`（如 Agent 自带定时任务的结果）写入一条 `isProactive` 记录——无用户消息、无 inbox，以「已有回复的进行中任务」落盘，App 按最终 `reply` 的同一路径（`completeRepliedTasks` → `completeTask`）立即完成并弹通知；对话里原样显示 Agent 发来的正文（复用普通回复样式，不做任何加工），不显示用户气泡、不滚底、不加引用。Agent 自己发起的一轮（无 LuluBot 任务）不影响任何任务：结束判定只遍历进行中任务，过程记录与思考态都以进行中任务为前提。
   - 任务结束：收到 `reply` 即完成。没有回复时由 **herdr 的 turn** 兜底：投递时记录 `hc send` 返回的 turn 为基线（`awaitTurnAfter`），turn 超过基线且空闲持续 `DispatchTask.turnSettleSeconds` 即本轮结束——有回复则完成，无回复则提醒 Agent 一次（`replyReminded`），仍无回复才失败。Agent 上报 `error`（如用量耗尽）直接失败并展示原话。
   - `reply` 等 Bot 工具在 server 进程内经 SQLite 单写事务（`CommitTasks`，`synchronous=FULL`；macOS 上 SQLite 使用 `fsync` 而非 `F_FULLFSYNC`，仅保证进程崩溃安全，掉电可能丢失最近数笔提交）落库并按 `CommitSeq` 连续应用内存镜像，不再由独立 MCP 进程经跨进程文件锁直写；App 侧修改任务一律走 server RPC，禁止拿旧副本整条写回覆盖。
   - **阶段 B 事务性发件箱（schema v3）**：同一话题的所有终端写操作（投递、追问、提醒、定时、中断、停机、按键）先与业务状态在同一个 SQLite 事务写入 `deliveries` 表，再由该话题唯一的串行 Worker 按 `priority DESC, seq ASC` 执行；控制操作（取消/强停）可抢占取消在途 IO，失败/崩溃两阶段恢复（发前重投，发后仅认 `send_token` 等可归因证据，不明记 `indeterminate`→`failed` 可手动重试）。看板回传/唤醒/子代理汇报与业务同事务写入 `board_deliveries` 逐事件分批消费（每批 ≤10 条且 ≤4000 rune，不截断单条），精确按 `FromThreadID` 路由（关闭保持关闭、绝不自动重开或改投）；旧 `PendingWake*` 字段/逻辑已从 server 彻底移除，历史挂起标记按需用 `scripts/oneoff/migrate_legacy_board_wakes.py` 一次性迁移，启动时扫描空闲 queued 自动 flush；启动与维护循环清理 7 天前终态发件箱/看板台账。永久不可达的 reply 正常 completed 并写看板事件/系统记录与 `dropped` 台账，不因回传失败回滚卡死 running；消息类 IO 超时先查 `send_token`，无法确认记 `indeterminate`。协作接力深度、项目自动唤醒次数与子代理自动唤醒额度上限均为 20（子代理独立计数，不消耗 Bot 间预算也不受 `CircuitBrokenByTurn` 误杀）。任务写盘强制 5×5 状态迁移矩阵（非法迁移返回 `ErrIllegalTransition` 并回滚事务；历史中间态 `running + Reply` 原样可读且取消时按 completed 结单仅执行一次副作用）；重试仅接受 failed/cancelled，先递增 `tasks.retry_epoch` 列（投递信封 `<lulubot task="..." attempt="...">`），`tasks.attempt_generation` 列在 claim 同事务写入，旧代迟到 MCP `reply`/`post` 与旧 ack 均被拒收，旧终端未退出时先 `stop(force)` 隔离；事务镜像采用 Undo Log 与 store 首错 latch。`state/lulubot.db` 的 `user_version` 自动顺序迁移到 v4（v2 迁移旧工具组名、v3 新增 `deliveries`、`board_deliveries`、`tasks.retry_epoch`、`tasks.attempt_generation`、v4 剥离已合入「生成制品」的 `artifactImage` / `artifactVideo` / `magpieImage` / `magpieVideo` 工具组名并保序去重，其余禁用项与 JSON 字段原样保留），高于 4 拒绝启动。
3. **编码子 Agent 零仓库污染**
   - `ExternalAgent.subagentLaunchCommand(cwd:)` 启动子 Agent 时**严禁**向目标 Git 仓库写入 `.mcp.json`、`CLAUDE.md`、`AGENTS.md` 或 `.agents/`，且必须剥离主 Bot 的 `--session-id` / `--resume` 参数。
4. **重置上下文与身份隔离**
   - 外部 Agent 会话使用 `bot.effectiveSessionId`（重置上下文时轮换 `bot.sessionId` 为新 UUID 并将 `hasConversation = false`），而 MCP 身份与记忆命名空间始终绑定 `bot.id` 与 `bot.memoryNamespace`，确保重置上下文不丢长期记忆与聊天记录。
   - 新建 Bot 的工作目录、herdr 会话名、记忆命名空间统一为 `bot-<id 前 6 位>`，不含名字（改名不移动目录：会话记录按目录路径存，移动就恢复不了）；只有引导创建的内置 Lulu 用 `lulu`（会话名 `bot-lulu`）。跨 Bot 共享协作目录固定为 `bots/shared/`（启动时自动创建并向各 Agent 放行访问，不参与孤儿历史清理；禁止根目录散放文件，统一按发起方 `task_id` 建 `bots/shared/<task_id>/` 并按角色分文件写入）。
   - Agent 命令统一经用户登录 shell（`LoginShell.wrap` → `zsh -ilc`）启动，支持 `.zshrc` 里的 alias / 函数；Lulu Bot 不设置也不清除 `CLAUDE_CONFIG_DIR` / `CODEX_HOME`，Agent 自身配置完全由用户 shell 决定（设置里没有「配置目录」）。
5. **高性能渲染**
   - 对话数据经 `BotConversationModel` 后台预编译为不可变 `PreparedTranscriptItem`（Markdown 解析、附件提取、内联与附件图片头尺寸、文件可达性与属性全在后台线程完成），主线程渲染热路径（滚动、打字、悬停）严禁磁盘 I/O 与同步解析；按 Bot 细粒度隔离，后台其他 Bot 更新零联动刷新；历史轮次通过 `ReplyEntryView` / `CompletedReplyView` / `UserMessageView` / `MarkdownBlockView` 实现 `Equatable` 隔离，回复悬停态仅由叶子 `HoverReplyActionBar` 观察。内联图片与附件图片共用 `ImagePixelSize.fitSize` 确定尺寸，加载前后行高严格一致。
   - **推送与缓存（Mac 与 iOS 共用）**：server 推给客户端的任务只走每个会话最近 `EngineProtocol.historyLimitPerConversation` 条的窗口（客户端从不显示更早的）；任务变化推 `.tasksChanged(TaskDelta)` 只带改动的条目，表达不了增量时才推整个窗口，禁止再整表推送；同一台 server 重连用 `EngineClient.reconnect()` 按事件位置补发；`EngineSession` 带 `SnapshotCache` 时按 server 地址把镜像与事件位置一起存盘，冷启动先显示缓存再补发（分享扩展不缓存）。改事件格式要递增 `EngineProtocol.version`。
   - **会话视图保活（Mac 与 iOS 同构）**：两端共用 `ConversationMountPool`（LRU 容量 6）。Mac 保活的是脱离窗口的 `TranscriptTableController`（脱离窗口后行内计时与扫光自动停止，不需要额外闸门），不做空闲预挂载；iOS 驱动 `ConversationNavigationHost` 的 `ChatViewController` 复用池，快照就绪后按侧栏顺序空闲预挂载并在内存警告时释放非栈内页。
   - **常驻循环动画禁止用 SwiftUI 逐帧动画**（`TimelineView(.animation)`、`repeatForever`、`phaseAnimator`）：它们会让整个窗口（长对话、可交互玻璃）每帧更新，Bot 工作时主线程约 50%、滚动不跟手；改用 Core Animation（见 `LuluBotDesign/BreathingDot.swift` 与 `LayerAnimations.swift` 的 `ShimmerLabel`）。放进独立 `NSHostingView` 也无效（同窗口共用刷新周期）。

6. **SwiftUI 与原生（UIKit / AppKit）的分工**
   - SwiftUI 只承载以展示为主、刷新不频繁的界面（设置、列表、详情、卡片内容）；对刷新时机敏感、要精确控制交互的部分一律用原生：菜单、输入框、手势、模态弹出、对话流。判断标准：会话运行中（任务进度、思考态持续推送）会被频繁重绘的区域，不放系统交互控件的 SwiftUI 实现。
   - SwiftUI `Menu` 每逢视图更新都会刷新展开中的菜单（`updateVisibleMenu`，`EquatableView` 也挡不住），按住的菜单项被替换后松手不触发；需要常驻的菜单按钮用 `UIButton.menu` + `showsMenuAsPrimaryAction`（Mac 用 `NSMenu`），菜单只在创建时设置（见 iOS `ChatBottomDock` 的 `ComposerAddMenu`）。
   - **两端菜单统一走一套模型**：`Sources/LuluBotDesign/MenuModel.swift` 的 `MenuModel` 声明菜单项 / 分组 / 子菜单，由 `NativeMenuButton`、`.nativeContextActions`、`NativeMenuBuilder` 渲染成 iOS `UIMenu` 与 Mac `NSMenu`；禁止再使用 SwiftUI `Menu` 与 `.contextMenu`（`DesignTokenUsageTests` 守卫）。
   - 遇到偶发的交互失效先抓证据（真机日志 / 探针）确认是否为 SwiftUI 刷新导致，确认后把那一块换成原生实现，不在 SwiftUI 上叠重试、延时、屏蔽等补丁。

---

## 4. 用户环境与钩子注入原则

1. **不改动用户级的 Agent 目录或文件**（`~/.claude*`、`~/.claude.json`、`~/.codex`、`~/.gemini`、`~/.agents` 等）。确有必要时必须先与用户确认，并在此处记录。
   - 用户可以自己改 Bot 的 `AGENTS.md`（托管块以外）、在 Bot 目录里加技能和 MCP 等 Agent 自身支持的能力：Lulu Bot 只管理自己写入的部分——托管块、`.mcp.json` 中的内置与共享 MCP（其余服务原样保留）、技能目录里指向共享技能目录的软链（用户的目录、软链与同名技能一律不动），JSON 配置一律合并写入。
   - Bot 运行约定（指令文件托管块）的正文只维护在 `BotInstructions.defaultTemplate`（Markdown 模板，`{{变量}}` 与 `{{#开关}}…{{/开关}}` 条件段落，变量与开关分别在 `variables(for:)` / `flags(for:)` 里加）；`WorkspaceProvisioner` 只负责渲染后写入托管块，不要在代码里拼接约定文本。本机可放 `~/.lulubot/shared/bot-instructions.md` 覆盖默认模板（重启 Lulu Bot 后所有 Bot 生效）。
   - Bot 指令文件统一为工作区根目录的 `AGENTS.md`（`instructionsFileName`）：Claude Code 的工作区设置写入 `"instructionFiles": "claude-md-or-agents-md"`（没有 CLAUDE.md 时读 AGENTS.md）。
   - lulubot 工具优先按 HTTP 注入（`adapter.Helpers.MCPHTTP`，server 起好本机 MCP 入口后写入）：Claude Code / Pi 写 `type: http` + `url` + `Authorization` 请求头，Codex 用 `-c mcp_servers.lulubot.url` 与 `http_headers`，agy 插件用 `url` + `headers`（请求头直接写入当次会话的 `mcp_config.json`）；入口起不来时同一处退回 `os.Executable()` 对应的 `lulubot mcp serve`。
   - 所有注入都落在 Bot 自己的工作目录：Claude Code `.claude/settings.local.json`、`.mcp.json`；Codex `.codex/hooks.json`；agy `.agents/plugins/lulubot`；Pi `.pi/mcp.json`（鹿鹿的 MCP 设 `exposure: direct` 与长超时）与 `.pi/extensions/lulubot-progress.ts`（Pi 没有命令式钩子，由扩展把生命周期事件按 Claude Code 钩子格式转给入口脚本）；共用入口脚本 `.lulubot/progress-hook.sh`。Pi 自己上报 OSC 7501（启动时设 `PI_PROGRAM_STATUS=1`），`msg` 是会话标题，与 agy 一样不展示。
   - 记忆工具（`bot_memory_search/list/save/update/delete`，记忆组 `BotToolGroup.memory`）在 server 内按次调用内置 `ai-memory` CLI（`AIMemoryCLI`，独立 HOME，新记忆一律存为 long），权限与搜索在 `BotMemory`：普通 Bot 只能增删改自己的命名空间、可读共享（`shared`），共享记忆只有 Lead 能写，Lead 可读写任意命名空间；ai-memory 的全文检索切不开中文，搜索在 Swift 里按子串匹配。不再注入独立的 memory MCP，旧配置里的 `memory` 条目会被清掉。关闭记忆组时同时去掉记忆工具、指令模板里的记忆段落与召回钩子。
   - 记忆召回（`MemoryBootHook`）：Claude Code / Codex / agy 的 `SessionStart` 调用 `.lulubot/memory-boot.sh`（agy 带参数 `agy`，输出 `injectSteps` 系统消息 JSON，任何情况都输出合法 JSON），以独立 HOME 执行内置 `ai-memory boot --quiet --namespace <bot.memoryNamespace>`，召回结果注入会话上下文。记忆库不存在、本 Bot 无记忆（boot 会回退到全局记忆，所有 Bot 共用一个库会串记忆）、ai-memory 缺失时一律静默空输出（agy 输出 `{}`）。
   - 需要改变 Agent 行为的设置一律用只对本次会话生效的启动参数：Codex `-c`（MCP、目录信任）与 `--enable hooks`，agy `--settings`，Pi `--approve`（只对本次信任工作目录），Claude Code `--allowedTools` 等。Pi 的记忆召回暂未接入（记忆工具照常可用）。
   - 读取用户目录只读（如列出 `~/.agents/skills`）。
   - 已确认的例外：Claude Code 启动时的「信任此目录」确认由运行时代为按下，Claude 会把 Bot 工作目录的信任记录写入它自己的配置（用户已授权）。
2. **钩子注入遵循高性能、不阻塞、可兼容、异常处理**：
   - 高性能：入口脚本只依赖 `/bin/sh` 与 `cat`；App 按事件记录过程，不轮询。
   - 不阻塞：入口脚本立即输出放行结果并退出，状态上报放到后台；钩子超时设为兜底值。
   - 可兼容：合并而不覆盖用户已有的钩子，重复准备不叠加；各 Agent 载荷归一到统一的活动模型。
   - 异常处理：`lulubot` 缺失、server 连不上或上报失败时静默放行（钩子进程最多存活 2 秒）；钩子配置文件无法解析时不覆盖、跳过钩子，照常投递——钩子失败绝不影响 Agent 执行与任务投递。
3. **Bot 终端无人值守，交互点能在 App 内处理就处理，不能则引导到终端**：
   - 提问走 `render`（Claude Code 禁用 `AskUserQuestion`）；计划审批没有意义，禁用 `EnterPlanMode` / `ExitPlanMode`。
   - herdr `blocked`：`permission` 在卡片上允许 / 拒绝（↩ / esc），单行 `question` 直接作答；MCP 表单（`MCP input:` 前缀）、`auth`、`unknown` 引导「在终端中处理」。
   - Bot 会话设置 `GIT_TERMINAL_PROMPT=0`、`GIT_EDITOR=true`，说明中要求不运行需要交互输入的命令。

## 5. 构建、测试、签名与验收命令

### Worktree 与子代理研发环境

- 并行改动或派子代理时用 `wt switch --create <branch> --no-cd` 新建独立 worktree，不要用 Agent 自带的 worktree isolation。项目钩子 `.config/wt.toml` 的 `pre-start` 会自动执行 `scripts/worktree-setup.sh`：软链主仓 `Apps/iOS/Frameworks`，用 APFS CoW 隔离复用主仓 SwiftPM 缓存、`herdr-core`/`ai-memory` 与 Xcode `SourcePackages`；目录已存在则跳过，不共享锁文件（SwiftPM 仅在 `Package.resolved` 一致时复用）。
- 项目钩子首次需由用户执行一次 `wt config approvals add` 审批，子代理不得代跑 `--yes`；未审批或手动新建的 worktree 可直接执行 `bash scripts/worktree-setup.sh <主仓路径>`（幂等，主仓内直接退出）。
- 验证统一走 `./scripts/wt-verify.sh`：`swift [filter]`、`go [pkg...]`、`ios`、`all`；首次运行会自动补做初始化，`swift`/`ios` 复用缓存并离线解析依赖（`ios` 默认编译 `generic/platform=iOS`，可用 `IOS_DESTINATION`、`IOS_DERIVED_DATA`、`IOS_PACKAGES_DIR`、`IOS_CODE_SIGNING_ALLOWED`、`IOS_DEVELOPMENT_TEAM` 覆盖）。完整签名与发布验收命令见下方。
- **禁止直接运行 `.build/debug/lulubot`**：它与 `.build/debug/LuluBot` 是同一个文件（macOS 文件系统大小写不敏感），是 SwiftPM 构建的 Mac App 本体而非 Go CLI；脱离 `.app` 运行（即使传 `--help`）会反复拉起服务进程打满本机进程数（`fork failed: resource temporarily unavailable`）。Go CLI 只用 `dist/LuluBot.app/Contents/Helpers/lulubot`、`/Applications/LuluBot.app/Contents/Helpers/lulubot`，或 `(cd server && mise exec -- go build -o /tmp/lulubot-cli ./cmd/lulubot)` 构建到 /tmp 的独立二进制，运行前先 `file` 确认。

**未初始化或依赖变更时的兜底**：未运行上述初始化脚本时，新 worktree 的 `.build` 为空，`swift build` / `swift test` 会重新克隆全部依赖，其中最慢的是 `swift-json-schema` 的子模块 `JSONTestSuite`（约 85M，从 GitHub 拉取，国内网络常常十几分钟甚至卡住；表现为 `swift-test` 长时间 0% CPU、没有编译子进程、`.build` 里只有依赖 checkout 而没有编译产物）。`Package.resolved` 与主仓库一致时先复用主仓库依赖：

- 复制依赖再构建：`cp -a <主仓库>/.build/checkouts .build/`（含隐藏文件，不要用软链）；版本不一致或有依赖变更时照常让 SwiftPM 自行解析。
- SwiftPM 仍要更新子模块时，把子模块的 Git URL 临时指向主仓库里已完整的副本（只对本次命令生效，不改全局配置）；缺少 `protocol.file.allow=always` 会报 `transport 'file' not allowed`：
  ```bash
  GIT_CONFIG_COUNT=3 \
  GIT_CONFIG_KEY_0="url.file://<主仓库>/.build/checkouts/swift-json-schema/.git/modules/Tests/OrderedJSONTests/JSONTestSuite.insteadOf" \
  GIT_CONFIG_VALUE_0="https://github.com/nst/JSONTestSuite" \
  GIT_CONFIG_KEY_1="url.file://<主仓库>/.build/checkouts/swift-json-schema/.git/modules/Tests/JSONValidationTests/JSON-Schema-Test-Suite.insteadOf" \
  GIT_CONFIG_VALUE_1="https://github.com/json-schema-org/JSON-Schema-Test-Suite.git" \
  GIT_CONFIG_KEY_2="protocol.file.allow" \
  GIT_CONFIG_VALUE_2="always" \
  swift test
  ```

```bash
# 1. 运行 Go 服务端与 Swift 客户端单元测试（全部通过且零 Swift 6 告警）
(cd server && mise exec -- go test -count=1 -race ./... && mise exec -- go vet ./...)
swift test

# 2. 构建并签名 Release 版（使用本机固定证书 "LuluBot Local Signing"，避免 TCC 权限失效）
./scripts/build-app.sh release

# 3. 安装并重启验证（pkill 与 open 之间务必 sleep 0.5 防止 LaunchServices 误激活退出中进程）
pkill -x LuluBot || true
sleep 0.5
rm -rf /Applications/LuluBot.app
cp -R dist/LuluBot.app /Applications/LuluBot.app
# 用干净环境拉起 App，避免透传当前 CLI / Agent 的环境变量
./scripts/launch-app.sh
sleep 1
pgrep -l LuluBot

# 3'. worktree / 分支验收：不装进 /Applications，用隔离沙箱脚本运行 dist 包（退出自动停掉对应 server / herdr-core 并清理状态目录）
./scripts/run-sandbox.sh

# 4. iOS 端（Xcode 工程引用仓库根的 SwiftPM 包；真机需在 Xcode 里为 LuluBotiOS target 选签名 Team）
#    a2ui 自带构建插件与宏：命令行需跳过信任校验（在 Xcode 里首次构建时点「信任」也可）
#    内置 Tailscale 的静态库不入库，首次构建与改动 Tools/tailnet 后先运行（Go 构建缓存让重复运行很快）
./scripts/build-ios-tailnet.sh
xcodebuild -project Apps/iOS/LuluBotiOS.xcodeproj -scheme LuluBotiOS -destination 'generic/platform=iOS Simulator' \
  -skipPackagePluginValidation -skipMacroValidation build
```

- 签名证书存于专用钥匙串（`scripts/signing-env.sh` 定义路径），由 `scripts/create-signing-cert.sh` 纯命令行创建，`build-app.sh` 签名前自动解锁，远程访问也不会弹窗；私钥丢失只能换新证书，所有用户升级时要重新授权，务必备份 `~/.config/lulubot/` 里的 p12 与口令。
- 分发：`scripts/release.sh` 用 ad-hoc 签名打 release 包（公开发布不使用个人证书），上传到 `maskzh/homebrew-tap` 的 Release（`lulubot-v<版本>`）并更新 `Casks/lulubot.rb`；版本号取自 `AppBundle/Info.plist`，同一版本只能发一次。用户安装：`brew install --cask maskzh/tap/lulubot`。
- **本机运行开发版必须隔离数据目录，严禁碰正在使用的 `~/.lulubot`**：
  - 只有 main 的 Release 版才能装进 `/Applications`（第 3 步）。worktree 或分支构建的 `dist/LuluBot.app` 必须带上 `LULUBOT_HOME=<临时目录>` 再启动，不要直接 `open` 它，也不要双击打开。开发版和正式版的 Bundle ID 相同，不隔离的话会和正式版共用 `~/.lulubot`。
  - 不隔离会出的问题：两个 `lulubot server` 同时运行；两个进程内 Tailscale 节点用同一份 `tailnet/` 状态和同一个主机名抢节点身份，手机端连不上；旧分支还会按老目录布局在 `~/.lulubot` 根目录写 `server.sock`、`features.json` 等文件，协议版本也和正式版不一致。
  - 分支里没有 `LULUBOT_HOME`（`BotStore.homeEnvName`）的话，不能在本机启动 App 或 server，只跑测试。
  - 验收完只结束自己启动的进程（按 PID），再删掉临时目录。发现正式版异常时，先用 `ps` 查一下有没有 `dist/` 路径下的 `lulubot server`，再检查 `~/.lulubot` 根目录有没有多出 `server.sock` 等文件。


> **提示**：在 CommandLineTools 环境下如遇 SDK 路径差异，可前置 `SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk`。修改 UI 后建议结合 `LULUBOT_DEBUG_UI=1` 触发各界面路由并截图验收。

---

## 6. 代码 Review 与整改准则

- **简化优先，拒绝补丁式修复**：代码越少、Bug 越少。遇到权限、状态或并发缺陷时，优先从源头收口、合并单一真相或删除冗余抽象，不在既有实现上层层叠 `if` 特判、状态标志或补丁分支。
- **警醒整改引入新 Review 项**：每轮 Review 整改后，先自查新增代码是否引入了新的边界条件、状态耦合或交互面；一旦出现「修一处补丁引发下一轮新问题」，立即停下来重审源头设计，而不是继续堆补丁。
- **独立评估评审意见，主动舍弃过度设计**：评审结论（尤其是偏防御型审查）不能全单照收；负责人须按真实使用场景评估收益与维护成本，对脱离实际、复杂度高于收益的过度设计项主动舍弃并写明取舍理由，只落地真缺陷与能做减法的架构改进。
