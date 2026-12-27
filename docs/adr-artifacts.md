# ADR：`generatedContent` 统一重构为 `Artifact`（制品）

- 状态：已采纳（2026-12-27 用户拍板规划 v2）
- 作者：Claude（架构师）｜发起：Lumi
- 修订对象：`docs/protocol-v14.md`（新增，取代 v13 中的 `generatedContents` 字段约定）、`AGENTS.md`（清理旧的 `magpieImage` / `generated-content` 约定）、新增 `docs/adr-artifacts.md`
- 规划来源：`artifacts-refactor-plan.md`（v2，含 7 项必改与 3 项拍板推荐）
- 分支：`refactor/artifacts-client-prep`（前置准备批次，不触碰 `server/`）；改名本体待 SQLite 阶段 A 合入后以单分支一次合入

> 术语更新（2026-12-27）：界面「话题」已改称「会话」，「默认话题」改称「主会话」，见 [adr-session-terminology.md](adr-session-terminology.md)；本文正文保留原词。

---

## 1. 背景与实证

同一套「server 托管、可被 `artifact://` 跨端引用的产出物」在仓内经历过两次改名，形成名实分裂：

| 时间 | 命名 | 落点 |
| :--- | :--- | :--- |
| 2026-12-19 | `artifacts` | 最早的目录、Scheme 与客户端命名 |
| 2026-12-20 | `generatedContent` / `generated-content` / 「生成内容」 | 服务端 `internal/generatedcontent`、磁盘目录 `~/.lulubot/generated-content/`、HTTP `/generated-content/`、Protocol v13 字段、CLI `lulubot content`、归档 `generatedContents/` |
| 本次 | 统一回 `Artifact`（制品） | 全仓一次对齐，不保留向前兼容层 |

名实分裂的实证：

- 跨端 Scheme 至今仍叫 `artifact://`，但服务端、协议、CLI、磁盘目录全部叫 `generatedContent` / `generated-content`；同一概念两套词汇并存，文档与代码互相指认成本高。
- 本机 11 个 Bot 中 **10 个关闭了生图 / 生视频**（`disabledToolGroups` 黑名单含 `magpieImage` / `magpieVideo`）。这一实证直接决定了迁移必须防 fail-open：若工具组改名后黑名单旧名被静默丢弃，升级会让 10 个本来关闭的 Bot 被误打开生图 / 生视频（生视频有成本）。
- 历史引用实测：18 个 `artifact://` 历史 id 继续有效；仅约 3 条旧图片绝对路径引用会随目录迁移失效（见 §7.3）。

结论：「生成内容」只描述了生产方式（网页 / 图片 / 视频都是产出物，而不是「内容生成」这一动作），无法覆盖将来扩展类型。统一到 **制品（Artifact）**，把「生产方式 / 媒体类型」降级为 `kind` 字段。

## 2. 核心定义与硬边界

> **制品（Artifact）** = 由 server 托管、可通过 `artifact://` 跨端引用的成品产出物；网页、图片、视频只是不同生产方式与媒体类型。

全仓（Go / Swift / 协议 / HTTP / CLI / 归档 / 文档 / Bot 指令模板）词汇一次对齐为 `Artifact`（中文「制品」，英文 `Artifact` / `Artifacts`），清零 `generatedContent` / `generated-content` / 「生成内容」，不保留向前兼容层。

三条硬边界（评审与实现都以此为准）：

1. **不收聊天附件、工作区文件、项目共享文件。** 制品只收 server 把成品落盘到制品库、并可通过 `artifact://` 引用的产出物。聊天附件（inbox / uploads）、Bot 工作区文件、`bots/shared/` 项目共享文件都不进入制品库，也不接受 `artifact://` 引用，仍走各自既有链路（`RemoteFiles` / 文件卡片 / 路径引用）。
2. **共模型，不共渲染和版本语义。** 网页 / 图片 / 视频共用 `ArtifactMeta` / `ArtifactVersion` / `ArtifactSource` / `ArtifactKind` 数据模型与托管框架，但渲染与版本语义各自独立：
   - 网页：可交互、严格沙箱预览，支持迭代发布递增版本 `v<N>`（`artifact_publish` + `/artifacts/<id>/v<N>/<path>`）；
   - 图片 / 视频：媒体文件，单版本成品（每次生成是新制品，不覆盖旧版本），HTTP 托管支持 `Range`，客户端走原生图片预览 / 原生播放器，不在网页沙箱里渲染。
3. **共归属，不糊成单一成本 / 权限开关。** 同一 Bot 生成的网页、图片、视频统一归属（`botId` / `botName`）并在同一列表与「制品」入口展示；但能力开关按工具组拆开：`artifacts` 为免费的发布与管理组，`artifactImage` / `artifactVideo`（依赖 Magpie、且视频有成本）各自独立开关，不合并成一个「制品开关」。

## 3. 全仓命名映射表

| 层级 | 现状 | 目标 |
| :--- | :--- | :--- |
| 产品文案（中 / 英） | 生成内容 / Generated Content | **制品 / Artifacts**（类型：网页 / 图片 / 视频） |
| 磁盘目录 | `~/.lulubot/generated-content/` | `~/.lulubot/artifacts/` |
| HTTP 路由前缀 | `/generated-content/<id>[/v<N>][/<path>]` | `/artifacts/<id>[/v<N>][/<path>]` |
| 跨端 Scheme | `artifact://<id>[/v<N>][/<asset>]` | 保持 `artifact://`，覆盖网页、图片、视频及扩展类型 |
| 线协议（Go + Swift） | Protocol v13：`generatedContents`、`deleteGeneratedContent` | **Protocol v14**：`artifacts`、`deleteArtifact`（不保留旧字段） |
| Go 服务端 | `internal/generatedcontent`、`GeneratedContentStore`（`generated_content_store.go`）、`GeneratedContentMeta/Version/Source/Kind` | **`internal/artifact`（单数包名，避免与局部变量 `artifacts` 冲突）**、`ArtifactStore`（`artifact_store.go`）、`ArtifactMeta/Version/Source/Kind` |
| Go CLI | `lulubot content list/delete` | `lulubot artifact list/delete`（`--bot` / `--kind web\|image\|video`） |
| Bot 归档包 | `FormatVersion = 1`，`generatedContents/` | 升级 `FormatVersion = 2`，目录与字段改为 `artifacts/` / `IncludeArtifacts` / `ArtifactIDMapping`；**导入 v1 旧包显式报错拒绝，绝不静默丢弃制品** |
| Swift Core / Kit / Client | `GeneratedContentItem.swift` + `Artifact.swift`、`GeneratedContentMediaCache`（`LuluBot/generated-content`）、`resolveGeneratedContent*URL` | 合并到 `Artifact.swift`、`ArtifactMediaCache`（`LuluBot/artifacts`）、`resolveArtifact*URL`、`EngineMirror.artifacts` |
| Swift Design | `GeneratedContentModel/Cards`、`DS.Surface.contentCoverFill/BadgeFill` | `ArtifactModel/Cards`、`DS.Surface.artifactCoverFill/BadgeFill` |
| macOS / iOS 文件 | `GeneratedContentWindow.swift`、`GeneratedContentView*.swift`、`GeneratedVideoPlayer.swift` | 重命名对齐 `Artifact*`（iOS 为同步文件夹，无需手改 `project.pbxproj`） |

## 4. 工具组、MCP 工具与媒体并入

### 4.1 工具组

三组，按 Bot 独立开关：

| 工具组 rawValue | 说明 |
| :--- | :--- |
| `artifacts` | 制品基础组：发布与管理（**rawValue 保持不变**，避免影响既有 5 个 Bot 与缩窄 `publish` 语义） |
| `artifactImage` | 图片制品，需开启 Magpie |
| `artifactVideo` | 视频制品，需开启 Magpie；生视频有成本，须支持按 Bot 单独关闭 |

- 注：`magpieSearch` 不在本次范围，另项处理。

### 4.2 MCP 工具名

对齐仓库「名词在前、动词在后」风格：

| 工具名 | 说明 |
| :--- | :--- |
| `artifact_publish` | 发布 / 迭代制品（网页） |
| `artifact_image_generate` | 生图 |
| `artifact_video_generate` | 生视频 |
| `artifact_generation_wait` | 等待异步生成结果 |
| `artifact_list` | 列出制品 |
| `artifact_read` | 读取制品内容或媒体元信息 |
| `artifact_delete` | 删除制品 |

`artifact_list` / `artifact_read` / `artifact_delete` 通过 `AltGroups` 让开启任一 `artifact*` 组的 Bot 均可用。

### 4.3 输入与输出约定

- 生成工具返回直接给出可粘贴片段：图片给 `![标题](artifact://<id>)`，视频给 `[标题](artifact://<id>)`；同时保留本机路径，但注明「仅供文件操作」。
- `reference_images` 与 `image` 参数同时接受 `artifact://<id>`，由 server 端解析为本地文件，消除 Bot 硬编码绝对路径。
- `artifact_read` 读取图片 / 视频等非文本制品时返回**结构化元信息**，不再强读二进制当 UTF-8：

```text
kind: image | video
width / height（图片）/ durationMs（视频）
bytes: 字节数
prompt / model（来自 source）
url: artifact://<id>（可跨端引用）
localPath: <LULUBOT_HOME>/artifacts/<id>/...（仅供本机文件操作）
```

方便多模态 Agent 看图 / 读视频元信息，再由 Agent 决定如何进一步访问本机路径。

## 5. 对话流呈现与飞书 IM 链路

### 5.1 展示策略

- **只有图片走内联大图**：`![alt](artifact://<id>)`，按 600px 缩略图解码，不直接解原始大图。
- **视频、网页、未知类型一律走卡片**：视频卡展示封面与时长，点击拉起原生播放器；避免内联视频拖垮滚动与内存。

### 5.2 点击按 `kind` 分派

| kind | 点击行为 |
| :--- | :--- |
| `web` | 沙箱网页预览窗 / Sheet |
| `image` | 原生图片预览（Mac Quick Look / iOS 多图预览） |
| `video` | 原生播放（Mac Quick Look / iOS `AVPlayerViewController`） |
| 未知类型 | 缓存后交给系统预览 |

### 5.3 渲染必须一起解决的 3 处坑

1. `ArtifactReference.extractLinks` 正则**排除前缀 `!`**，防止 `![alt](artifact://id)` 既内联又重复生成一张卡片。
2. 行高预测 `imagePixelSizes` 改用 **`artifact://` canonical 字符串作 key**（避免 `url.path` 撞 key），尺寸从镜像 `meta.width / height` 读取；meta 缺失或制品已删除时给固定高度占位，并在收到 `artifacts` 事件时失效受影响行高缓存。
3. 跨服隔离：`artifact://` 仅在**当前会话所属 `ServerConnection`** 内解析；搜索结果与制品网格均按 `(serverId, artifactId)` 唯一标识。

### 5.4 飞书 IM 链路补齐

`server/internal/im/feishu_local_image.go` 的 `ResolveLocalImagePath` 增加 `artifact://` 解析（覆盖回复内联图与 A2UI `Image`），确保回飞书图片不丢，并补单测。

## 6. 双端一级「制品（Artifacts）」入口

### 6.1 iOS `UITabBarController`（4 Tab）

- 前置重构（本分支提交 3）：将 `ConversationNavigationHost.swift` 中硬编码的 3 Tab（`allNavigationControllers` / `activeNavigationController`）改为 **Tab 注册表**，保证字号同步、移除 server 出栈、缓存清理不会遗漏新 Tab。
- 新增 `artifactsTab`（`制品` / `Artifacts`，`square.grid.2x2`），Tab 顺序：`对话` / `项目` / **`制品`** / 独立 `UISearchTab`。
- 根页规范：
  - 使用 `configureHomeRoot` 左对齐 28pt 加粗标题「制品」；
  - `typeSizeChanged` 显式刷新 UIKit `ArtifactsViewController` 根页；
  - 右上角**不新增独立类型按钮**，把类型筛选（全部 / 网页 / 图片 / 视频 + 计数）合并进现有「服务器 + 筛选」菜单分区，与对话 / 项目 / 搜索共用 `HomeFilterState`；
  - 根页**关闭底部 toolbar**（避免与 Tab Bar 重叠），全局搜索统一接入 `UISearchTab`（`HomeSearchView` 增加「制品」分组）；
  - 增加 `LULUBOT_DEBUG_HOME_SECTION=artifacts` 供模拟器截图验收。

### 6.2 macOS 入口

- 前置重构（本分支提交 2）：将 `ChatShell` 的主区布尔开关重构成枚举 `MainDestination { case conversation; case projectHome(ProjectHomeRef) }`（后续主体分支直接追加无参 `case artifacts`），不叠加新布尔值。
- 左侧 `BotRail` 底部辅助按钮组首位增加「制品」（`square.grid.2x2`，选中高亮），点击在主窗口主区展示制品网格（与 `ProjectHomeView` 同构）；
- 具体网页仍走独立预览窗 `ArtifactWebWindowController`。

### 6.3 聊天页「更多」菜单入口收口（2026-12-27 拍板补充）

统一为 Artifacts 后，**双端聊天页「更多」菜单里的「查看生成内容 / 查看制品」入口全部去掉**，制品统一收口到双端一级入口（iOS 独立制品 Tab + Mac 左侧栏主区「制品」入口）；`AGENTS.md` 中对应的单聊 / 项目话题「更多」菜单说明同步移除该项。据此简化主体分支范围：

- iOS 移除聊天页推入的按 Bot 过滤二级制品页，以及对应的 `onOpenGeneratedContent` / `pushGeneratedContent` 回调（根页不保留底部 toolbar）；
- Mac 移除独立列表窗口 `GeneratedContentWindowController`（改名为 `Artifact*` 时一并删除）与 `ArtifactBotFilter`；`MainDestination.artifacts` 不带任何 Bot 过滤参数；独立聊天窗口不再有「激活主窗口并切到该 Bot 制品」的入口；
- 仅保留网页预览独立窗（`ArtifactWebWindowController`）。

> 注：本前置分支（`refactor/artifacts-client-prep`）保持零行为变更，只把上述决定固化进本 ADR，旧入口的实际删除放到主体分支统一执行。

## 7. 防 fail-open 一次性迁移契约

### 7.1 工具组改名迁移（阻断级）

`disabledToolGroups` 是黑名单，`sanitizeDisabledToolGroups` 遇到旧名会静默丢弃，导致本机 10 个已关闭生图 / 生视频的 Bot 升级后被误打开。

- 一次性迁移必须写进 server 启动流程：在**读取 Bot 之前**执行一次，随 SQLite 一次 `user_version` 迁移落盘，将 `magpieImage` → `artifactImage`、`magpieVideo` → `artifactVideo`；
- 先写回归失败测试再实现；
- **于所有 server 升级后的下个版本删除该一次性迁移代码**（写入本 ADR 作为排期契约）；
- **追加到 SQLite 阶段 A 契约**：`legacyjson` 导入 `bots.json` 时遇到未知工具组直接拒绝导入（fail-closed），防止跳版本升级绕过迁移。

### 7.2 目录迁移（`store.Open` 之前执行）

- 仅存在 `generated-content/` 且不存在 `artifacts/` 时，直接原子 `os.Rename` 到 `artifacts/`；
- **两个目录同时存在时拒绝启动**（不合并、不建软链、不双读）。

### 7.3 明确的不兼容代价

- 历史聊天记录不改写：实测仅约 **3 条旧图片绝对路径引用**失效；18 个 `artifact://` 历史 id 继续有效；
- 旧 Bot 归档包（v1）导入**显式拒绝**，绝不静默丢弃制品；
- 客户端缓存不写清理代码：Mac 装机时手动删 `~/Library/Caches/LuluBot/generated-content`，iOS 交系统回收。

## 8. 落地分步

1. **现在即可并行（零 `server/` 冲突，独立 MR）**：
   - 追加 `legacyjson` 未知工具组 fail-closed 门禁到 SQLite 阶段 A 契约；
   - 客户端前置重构 ①：iOS `ConversationNavigationHost` Tab 注册表化（本分支提交 3）；
   - 客户端前置重构 ②：macOS `ChatShell` 主区 `MainDestination` 枚举化（本分支提交 2）；
   - 本 ADR（本分支提交 1）。
2. **等 SQLite 阶段 A（A3–A4）合入 `main` 后，单分支一次合入改名本体（Protocol v14）**：
   - Go Server（含 SQLite `user_version` 迁移 + `internal/artifact` + MCP 工具 / 飞书解析 / CLI / v2 归档 + ADR 落地）；
   - Swift Core / Kit / Client / Design；
   - iOS 4 Tab & 全局搜索、macOS 主区制品页；
   - 全量 Go `-race` & Swift 测试 + iOS 模拟器 / macOS 截图看图验收后一次性合入并装机。
