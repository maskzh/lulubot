# LuluBot 设计规范（色彩与组件）

> 本文是设计系统的完整参考手册：列出全部令牌、档位和共享组件，以及各自的使用场景。硬性红线与守卫说明以 `AGENTS.md` 第 2 节为准，两处冲突时先改代码令牌，再同步两份文档。
> 唯一数据源：`Sources/LuluBotDesign/DesignTokens.swift`（`BrandTheme` / `DS.*`），Mac 与 iOS 共用；Mac 专属的 AppKit 桥接放在 `Sources/LuluBot/UI/DesignSystem.swift`。
> 总览图：`docs/screenshots/design-system.png`（用真实令牌和组件按浅色 / 深色各渲染一版）。

## 0. 总原则

### 设计原则（设计师把关，改规范前先过这几条）

1. **层级先靠排版**：区分层级的顺序是 位置 / 留白 → 字重 → 灰阶 → 字号，彩色排在最后。同一列表里相邻两级至少差一个维度（如字重 semibold → regular）。
2. **一个视图一个焦点**：一屏只有一个实心主按钮、一个 headline 层级；其余降为次要样式。
3. **颜色是信号，不是装饰**：彩色只用来表示「可推进」（品牌）和「状态」（StatusColor），面积越小越好；强调、选中、未读优先用字重、实心符号和灰阶表达。
4. **状态不只靠颜色**：状态同时有形状 / 动画 / 文字中的至少一种辅助（工作中 = 品牌色呼吸点，等你处理 = 橙点 + 文案），保证色弱和减弱动态效果下仍可辨认。
5. **原生优先**：系统控件、系统语义色、系统字体样式能解决的不自绘；Mac 对齐 macOS 自带 App，iOS 对齐 iOS 自带 App。
6. **双端同构、明暗同权**：同一语义在 Mac / iOS、浅色 / 深色下用同一个令牌，任何改动都要两端两色同时成立。

1. **对齐 Apple HIG**：颜色只用系统语义色（系统 red / orange / green / blue 与 label、分级填充会自动适配浅色、深色和增强对比度），系统控件保持原生表现，iOS 独立页面以 Apple 自家 App 为准。
2. **组件里不写颜色值和尺寸数字**，只引用具名令牌；确实需要新值时先在 `DesignTokens.swift` 加令牌，并写中文注释说明用途。
3. **明暗主题由令牌负责**：令牌要么基于系统语义色（`.primary`、系统分级填充、`labelColor`），要么用 `dynamicColor(light:dark:)` 给两套值；组件里**不写 `colorScheme == .dark ? … : …` 分支**。
4. **颜色只表达语义，强调靠灰阶与字重**：强调、层级与重点一律用灰阶四档（primary → quaternary）与字重（regular / medium / semibold）表达，不靠彩色；品牌色只表示「可推进 / 你选了它」，状态色只表示状态；装饰性用色只在「开始」场景出现。
5. **尺寸按 Mac 点数书写**，iOS 在 `pt()` 里统一乘平台倍率 16/13 再取整，组件不碰倍率。
6. `DesignTokenUsageTests` 自动守卫，以下写法都会被拦截：
   - 颜色：内联系统分级填充、`Color(white:)`、字面量透明度灰值、组件直接写系统彩色（`.red` / `.orange` / `.green` / `.blue` 等）、写死 RGB、`Color.accentColor`；
   - 控件：裸写 `.buttonStyle(.borderedProminent)` / `.tint(.gray)`、自建文本详情浮层、SwiftUI `Menu` / `.contextMenu`；
   - 尺寸与透明度：内联间距 / 内边距 / 圆角 / 字号 / 宽高（≥ 2）/ 线宽数字、以字面量给颜色调透明度（`opacity(0)` 渐变透明端点除外）、组件里换算平台倍率；
   - 品牌色分量 `0.69 / 0.42 / 0.19` 只能出现在 `BrandPalette`。
   - 豁免只有三处：品牌插画调色板 `FawnFacePainter`、IM 来源贴纸 `UserMessageView`、iOS 按住说话浮层 `ChatVoiceInput`。

---

## 1. 色彩

### 1.1 品牌色（焦糖 / 鹿皮色）

| 令牌 | 值 | 用途 |
|---|---|---|
| `BrandTheme.accent` | sRGB `0.69 / 0.42 / 0.19`，数值唯一来源 `BrandPalette`（LuluBotCore），AppKit `nsAccent` 与菜单栏位图同样引用；与 `Assets.xcassets/AccentColor` 同值 | **T1 实心**：用户气泡、发送按钮、内容内主按钮、首字头像底、选中外环、确认勾选、光标、Markdown 链接 |
| `BrandTheme.onAccent` | 白 | 品牌实心底上的前景 |
| `BrandTheme.userBubbleFill` | = `accent` | 用户消息气泡 |
| `BrandTheme.subtleTintFill` | `accent.quaternary` | **T2 浅色**：Lead 身份标签底、激活的筛选 / 搜索 / 更多按钮、新动态高亮 |
| `BrandTheme.selectionTintFill` | 浅色 `accent.quaternary` / 深色 `accent.tertiary` | 列表选项、服务器图标格子的选中底 |
| `DS.Surface.tabPillFill` | = `subtleTintFill` | 设置页签选中胶囊 |
| `BrandTheme.focusRing` | `accent.secondary` | 自绘控件的聚焦描边 |
| `BrandTheme.chartPalette` | `accent, teal, indigo, blue, pink, mint, gray` | 图表系列色，按顺序取 |

**「推进中」也用品牌色**：工作中 / 执行中的状态点与「执行中」徽标用 `accent`（`DS.StatusColor.working`），因为 Bot 正在推进你的任务，与 T1 语义一致；为避免撞义，「未读」一律用字重 / 数字表达，不用品牌色。

**禁区（不用品牌色）**：其他运行状态（等你处理、异常、空闲、离线）、数量 / 信息徽标、制品类型图标与封面占位、悬停态、大面积装饰。主按钮统一用 `.brandProminentButtonStyle()`；严禁对聊天根视图挂 `.tint(BrandTheme.accent)`。

### 1.2 灰阶（中性色）：一条梯度

**前景：系统四档**（不写 `.primary.opacity(x)`）

| 档位 | 用途 |
|---|---|
| `.primary` | 正文、标题、按下 / 悬停后的图标 |
| `.secondary` | 次要说明、时间、未选中的图标与页签、键帽文字、信息徽标文字 |
| `.tertiary` | 占位图标、未勾选的选择框、禁用前景 |
| `.quaternary` | 极弱提示 |

**填充：三档 + 内容块底**（系统分级填充在 Mac / iOS、浅色 / 深色下各由系统取值，档位之间的层级保持不变）

| 档位 | 令牌 | 系统样式 | 用途 |
|---|---|---|---|
| 最浅 | `DS.Surface.subtleFill` | `.fill.quaternary` | 内容内静态浅容器：等待处理选项行、子 Agent 面板、文件 / 链接卡片、快捷指令、卡片内搜索框、未选中 chips |
| 最浅 | `DS.Surface.hoverFill` | `.fill.quaternary` | 整行 / 胶囊 / 标签 / 头像悬停（`DS.Motion.hover` 淡入） |
| 中 | `DS.Surface.infoBadgeFill` | `.fill.tertiary` | 信息徽标（定时任务数、子代理数）、快捷键键帽、member 身份标签、A2UI 状态角标 |
| 中 | `DS.Surface.placeholderFill` | `.fill.tertiary` | 图片 / 媒体加载占位、制品骨架卡 |
| 中 | `DS.Surface.iconHoverFill` | `.fill.tertiary` | 图标按钮悬停（即时出现） |
| 中 | `DS.Surface.pressedFill` | `.fill.tertiary` | 按下态叠加（侧栏分段控件） |
| 中 | `DS.Surface.menuHighlightFill` | `.fill.tertiary` | 自绘浮动菜单行高亮（`@` 菜单） |
| 深 | `DS.Surface.sidebarSelectionFill` | `.fill.secondary` | 侧栏列表选中 |
| 内容块 | `DS.Surface.blockFill` | 浅色黑 3.5% / 深色白 6% | 代码块、Markdown 表头、内容内卡片（A2UI 卡片、IM 配置面板、引导检测区）。这是唯一的固定 RGBA 填充：iOS List 单元格里的系统填充会被抬深，所以这里不用系统样式 |
| 抬起 | `DS.Surface.fieldFill` | 浅色白 76% / 深色白 5.5% | 卡片内输入框（A2UI 文本框） |

行内代码底 `DS.Surface.inlineCodeFill`（系统四级标签色减半，SwiftUI 与原生 Markdown 共用 `inlineCodeFillNSColor` / `inlineCodeFillUIColor`）。

原生侧（UIKit / AppKit 视图）：文字与图标直接用系统 `label` / `secondaryLabel` / `tertiaryLabel` / `quaternaryLabel`（与 SwiftUI 前景四档同源）；浅容器底用 `DS.Surface.subtleFillUIColor`；细描边用 `label` × `DS.Stroke.subtleBorderOpacity`；页面底用 `pageBackgroundNSColor` / `pageBackgroundUIColor`。

**描边：四档**

| 令牌 | 值 | 用途 |
|---|---|---|
| `DS.Stroke.divider` | `primary` 6% | 卡片 Header 与正文之间的分割线；侧栏分割线（`sidebarSeparator`） |
| `DS.Stroke.subtleBorder` | `primary` 10% | 卡片、徽标、键帽、媒体卡片默认的细描边 |
| `DS.Stroke.controlBorder` | `primary` 12% | 输入框、搜索框、未选中 chips |
| `DS.Stroke.hoverBorder` | `primary` 22% | 媒体 / 文件卡片悬停描边 |

线宽：`thin 0.5`、`hairline 0.75`、`focus 1.5`、`selectionRing 2`、`dropRing 3`。

**不透明中性面**

| 令牌 | 浅色 | 深色 | 用途 |
|---|---|---|---|
| `DS.Surface.pageBackground` | `#FFFFFF` | 系统 `windowBackground` / `systemBackground` | 全局页面底 |
| `DS.Surface.sidebarBackground`（Mac） | 系统 `underPageBackgroundColor`（#F6F6F6） | 同左（#282828，比主区 #1E1E1E 亮一档） | 纯色侧栏 |
| `DS.Surface.sidebarSegmentTrackFill` | `#EBEBEB`（中性灰，比侧栏深一档） | `0.196 / 0.196 / 0.204` | 侧栏三段切换器外轨 |
| `DS.Surface.sidebarSegmentFill` | 白 | `0.294 / 0.294 / 0.306` | 切换器选中胶囊 |
| `DS.Surface.artifactCoverFill` | systemGray6 | `#1C1C1E` | 制品封面占位 |
| `DS.Surface.avatarNeutralFill` | 黑 8% | 白 14% | Emoji 头像圆底（不受 vibrant 影响） |
| `DS.Surface.artifactBadgeFill` | 白 88% | 黑 88% | 制品卡片角标 |

**嵌套规则**：容器里的元素只能沿半透明梯度往深走一档（`blockFill` / `subtleFill` 容器里的图标底、角标用 `infoBadgeFill`）；不透明中性面（`artifactCoverFill` 等）只能直接铺在页面或作整幅封面，**不得嵌进半透明容器**，否则会出现比容器还浅、偏冷的「浮片」。

**蒙层与玻璃**

| 令牌 | 用途 |
|---|---|
| `DS.Surface.mediaScrim`（黑 55%，明暗一致） | 压在图片 / 视频上的角标、时长、悬停打开图标 |
| `DS.Surface.floatingGlassScrim` / `Tint` / `Rim` / `Shadow` | 漂浮轻提示与通知的玻璃内衬、着色、描边、投影 |

**豁免**：只有两处自绘拟物材质可以写自定义灰值：IM 来源贴纸（`UserMessageView`）、iOS 按住说话浮层（`ChatVoiceInput`）。投影色不受灰阶守卫约束。

### 1.3 状态与提示色（`DS.StatusColor`，对齐 HIG）

色相只表达一种意思：**品牌焦糖 = 进行中，绿 = 可用 / 成功，橙 = 需要注意，红 = 错误 / 破坏 / 通知，蓝 = 提示信息**。组件禁止直接写系统彩色。

| 令牌 | 系统色 | 用途 |
|---|---|---|
| `working` | `BrandTheme.accent`（配呼吸动画） | 工作中、执行中、运行中、多会话忙碌点 |
| `idle` | green | 空闲、在线可用（静态圆点）、定时任务已启用 |
| `success` | green | 已连接、操作成功、下载完成 |
| `blocked` | orange | 等你处理：等待确认、权限请求、子 Agent 阻塞、项目待确认圆点 |
| `connecting` | `.secondary` | 首次连接中（转圈等待），断开 / 重连中用 `warning` |
| `warning` | orange | 可恢复的警告：保存 / 测试失败提示、未找到 Agent、断开、权限警示、定时任务失败汇总、谨慎操作（归档项目） |
| `error` | red | 失败、异常、被拒绝、表单校验错误、快捷键冲突 |
| `destructive` | red | 破坏性操作的图标与文字（删除、取消录音）；系统按钮与菜单优先用 `role: .destructive` |
| `notificationBadge` | red | 未读数量角标（对齐系统 App 图标角标） |
| `recording` | red | 正在录音指示 |
| `info` | blue | 提示信息（登录 / 认证类引导） |
| `offline` | `.secondary` | 离线、未配置、未启用、未连接、暂停 |
| `leadStarTop` / `leadStarBottom` | 金黄渐变 | Lead 星标（仿 ⭐，不用品牌色） |
| `tintFill(_:)` | 状态色 `.quaternary` | 状态色浅底（警示图标圆底、定时任务告警角标），与品牌 `subtleTintFill` 同一算法 |

实心彩色底（品牌、状态色）与 `mediaScrim` 上的前景：品牌底用 `BrandTheme.onAccent`，状态色实心底与蒙层上用白色。

原生例外（保持 Apple 原生表现）：侧栏右键目标描边用系统 `controlAccentColor`（同 Finder）；`NSMenu` 破坏性菜单项用 `NSColor.systemRed`。

### 1.4 语义暖色（内联标签）

`DS.SemanticColor` 把 16 种 `InlineToken.Kind` 收成 3 个层级，每层都有明暗两套文字 / 图标 / 底 / 描边：

| 层级 | 覆盖 | 浅色 | 深色 |
|---|---|---|---|
| `mention` 协作 | `@Bot` | 深焦糖 | 暖杏金 |
| `capability` 能力 | 工具、技能、提醒、日历、备忘录、快捷指令、记忆 | 暖陶土 | 暖赤陶 |
| `context` 上下文 | 文件、图片、视频、音频、链接、截图、选区、引用 | 暖石 | 暖米灰 |
| `composerPillSpec` 输入框胶囊 | 输入框里所有内联胶囊 | 中性灰（靠 SF Symbol 区分类型） | 中性浅灰 |

其他专用色：列表左右滑 `DS.SwipeAction`（`primary` 品牌色 / `toggle` 靛蓝 / `neutral` 灰，删除用系统 `role: .destructive`）；主动推送 Callout `DS.Proactive.barColor`（品牌色 + 不透明度）。

---

## 2. 尺寸与排版

| 类别 | 令牌 | 档位（Mac pt，iOS ×16/13 取整） |
|---|---|---|
| 间距 | `DS.Spacing` | `xxs 2 / xs 4 / sm 6 / md 8 / lg 10 / xl 12 / xxl 16 / section 20 / xxxl 24` |
| 对话流间距 | `DS.TranscriptGap` | 块内 10、同一发言人 6、换发言人 / 跨任务 16、分隔 16；只能通过 `TranscriptSpacing.gap(prev, next)` 取 |
| 圆角 | `DS.Radius` | `xs 6 / sm 8 / md 10 / lg 12 / xl 14 / xxl 16 / panel 20 / bubble 18（胶囊高 36 的一半）`；浮动菜单外框另见 `DS.Popover.cornerRadius` |
| 字号 | `DS.FontSize` | `xs 11 / md 12.5 / base 13 / lg 14 / xl 16`（iOS 换算为 14 / 15 / 16 / 17 / 20，原 11.5 档已并入 xs）；正文、标题、列表等一律用系统语义字号（支持动态字体），只有卡片、角标、键帽等需要精确对齐的紧凑元素才用 `DS.FontSize` |
| 行距 | `DS.Typography` | `lineSpacing 3`、`codeLineSpacing 2`；`shortcut` 为等宽数字的键帽字体 |
| 文字层级 | `DS.Typography` | `listTitle`（headline / semibold：Bot 名、项目名、顶层条目）→ `listItemTitle`（body / regular：嵌套在项目下的会话）→ `listMeta`（subheadline + `.secondary`：时间、摘要）；嵌套条目有未读时用 `listItemTitleUnread`（body / semibold），用字重而不是颜色提示；分组小标题 `sectionHeader`（subheadline / semibold，Mac 侧栏分组同用）；选中只铺底色、不改字重；文字只用 regular / semibold 两档，medium 只留给图标与胶囊；紧凑档（网格卡片、对话内卡片、搜索分组头）用 `compactTitle`（subheadline / semibold）与 `compactMeta`（footnote + `.secondary`），比列表档小一档；列表 / 卡片文字一律走这些令牌，不手写 headline / subheadline |
| 头像 | `DS.Avatar` | `xs 16 / sm 20 / md 24 / lg 28 / xl 36 / chatList 39 / sheet 48 / empty 56 / detail 88` |
| 控件 | `DS.Control` | 名字旁 Agent 标识图标 11.5（顶栏、侧栏、iOS 列表统一）、胶囊高 36、发送按钮 26、行内图标按钮 22、回复操作 20、页签 40×28、未读角标高 16、状态圆点 7、设置图标容器 24、设置 Agent 图标 20、节点图标 32、状态小胶囊高 26 |
| 描边线宽 | `DS.Stroke` | `thin 0.5 / hairline 0.75 / dividerWidth 1 / focus 1.5 / selectionRing 2 / dropRing 3` |
| 气泡 | `DS.Bubble` | 内边距 13×9 |
| 浮层 | `DS.Popover` | 外框圆角 12（iOS 34）、内边距 6，行圆角 = 外框 − 内边距（同心） |
| 布局 | `DS.Layout` | 卡片宽 260–460、图片最大 360×260（iOS 宽 276）、Sheet 宽高比例与上下限 |
| 动效 | `DS.Motion` | `quick 0.18`、`standard 0.22`、`popover` / `morph` 弹簧、`hover 0.12`、`jumpFlash 0.9s`；都要经过 `DS.Motion.resolve(_:reduceMotion:)` |

- **列表标题字重按列表语义取，不按行数取**：
  - 对话列表（每个 Bot 一行，数量少）与制品列表：标题固定用 `listTitle`（semibold），未读只靠角标，对齐「信息」「备忘录」；
  - 项目会话列表（项目下会话多、像收件箱）：标题用 `listItemTitle`（regular），有未读时升为 `listItemTitleUnread`（semibold）并配角标，用字重表示已读还是未读（同 Gmail / Outlook），同时与项目名拉开层级；
  - 单行条目（设置项、菜单）用 regular；新增列表先归入上面其中一类，不要自创第三种规则。
- 不在档位上的值就近取档（3→2、5→4）；组件里的具名常量（如 `A2UIMetrics`）取值也要来自 DS。只有组件私有的几何比例、阈值与动画时长（如徽标镂空比例、渐隐曲线、进度动画时长）可以写成带中文注释的具名常量；落在档位上的尺寸一律引用 DS。
- 菜单栏位图（`LuluBotMenuBarKit`）按像素网格绘制模板图标，几何与黑白模板色保留在渲染器内；品牌色仍引用 `BrandPalette`。
- **同心圆角**（HIG）：嵌套形状的内圆角 = 外圆角 − 内边距，例如浮动菜单行 `DS.Popover.rowCornerRadius = cornerRadius − containerPadding`、输入胶囊 18 = 发送按钮半径 13 + 边距 5、`@` 菜单空态内边距 = `containerPadding + rowHorizontalPadding`。
- iOS 独立页面（对话列表、服务器设置）里对齐 Apple 自家 App 的列表边距与行距保留 iOS 原生点数（如 `BotListRowMetrics`），不强行套 Mac 档位。

---

## 3. 组件

### 3.1 共享组件清单（`Sources/LuluBotDesign`，两端共用）

| 组件 | 规范 |
|---|---|
| `.brandProminentButtonStyle()` | 内容内唯一的主按钮样式（品牌实心）；系统默认按钮仍跟随用户的系统强调色 |
| `.neutralBorderedButtonStyle()` | 中性次要按钮（拒绝、退出登录）：系统 bordered 灰底，标签文字用 `.primary` |
| `.tint(.primary)` / `.tint(.secondary)` | 无边框按钮、菜单按钮、`Toggle` 等系统控件不想带品牌色时的中性着色约定 |
| `.infoChip(fill:)` | 信息微胶囊外壳（模型标签、定时任务数、话题数）：`.caption` 中等字重 + 统一内边距 + `infoBadgeFill` 胶囊；内容整体 `.secondary`（含厂商图标），同排并列时等高同灰，告警 / 活跃态只换前景与底色 |
| `RoleBadge(title:kind:)` | 身份标签：lead = `accent` + `subtleTintFill`；member = `.secondary` + `infoBadgeFill` |
| `ServerIconTile(icon:isSelected:)` | 服务器图标格子：选中 = `accent` + `selectionTintFill`，不加描边；未选中为中性 |
| `UnreadCountBadge(count:)` | 未读数角标，上限 99+；当前激活的 Tab / 分段 / 展开的项目不显示 |
| `ShortcutKeycap(text:)` | 快捷键键帽：`.secondary` 字 + `infoBadgeFill` + `subtleBorder` |
| `BotAvatar` / `GroupAvatar` | 头像与群头像；传状态即带徽标（真镂空；`ProjectIconTile` 负责人角标同样真镂空，调用方不传底色），`emojiScale` 按尺寸自动取值，禁止手调 |
| `CopyIconButton` | 拷贝图标按钮，文案「拷贝 / 已拷贝」，拷贝后同色打勾 |
| `.textDetailPopover(...)` | 「查看原文 / 全文」的唯一入口：Mac 显示居中 Sheet，iOS 显示可拖动 sheet |
| `ToastCapsule` | 轻提示胶囊，从顶栏下方居中滑入 |
| `NoticeBanner` | 卡片内的提示条 |
| `BlockedPromptCard` / `BlockedPromptDock` | 等待处理浮层：选项行用 `subtleFill` |
| `InlineA2UISurfaceCard` | A2UI 交互卡片：`blockFill` 底 + `subtleBorder` + `divider` 分割；状态角标无描边（「已提交」`accent` + `subtleTintFill`，其余 `.secondary` + `infoBadgeFill`）；校验错误用 `StatusColor.error` |
| `MediaCards` / `ArtifactCards` | 媒体 / 文件 / 制品卡片：默认 `subtleBorder`，悬停 `hoverBorder`，占位 `placeholderFill`，压图文字用 `mediaScrim`；制品有网格与列表两种布局（`ArtifactCard(layout:)`，列表为通栏行：`DS.Layout.artifactListThumbSize` 缩略图（iOS 44pt，`Radius.xs` + 发丝边框，图上不放任何角标）+ 单行 `.headline` 标题（同对话 / 项目列表）（右上角 `listMeta` 时间，同对话列表）+ `listMeta` 副标题「类型[ · v版本] · Bot」，行间为系统 `List` 分隔线（从文字起点起，首行上方与末行下方不画），点按 / 悬停反馈走系统与 `hoverRow`，右侧不放元素；两端共用 `ArtifactEntryList`，Mac 与 iOS 都是原生 `.plain` 列表） |
| `MentionMenuView` | `@` 菜单，唯一保留的自绘浮层（同心圆角 + `menuHighlightFill`） |
| `BotSessionHeader` / `GroupSessionHeader` | 顶部 Liquid Glass 胶囊会话标题 |
| `ReplyActionBar` | 回复操作栏：Mac 悬停时出现；iOS 改为长按菜单 |
| `FawnSpots` / `LuluAvatar` | 品牌元素：斑点只出现在「开始」场景；Lulu 形象只有 `FawnFacePainter` 一份定义 |

### 3.2 交互状态

| 类别 | 悬停 | 选中 | 共享入口 |
|---|---|---|---|
| 图标按钮 | 圆形 `iconHoverFill`（即时）+ 前景 secondary→primary；固定方形热区，行内 22pt | — | `.hoverIconButton()` |
| 文字按钮 / 行内小图标 | 只提亮前景 secondary→primary | — | `.hoverTextButton()` |
| 整行 / 胶囊 / 标签 / 头像 | 按元素形状铺 `hoverFill` | 用 `selectionTintFill` / `tabPillFill` / 品牌外环，选中时不叠悬停底 | `.hoverRow(in:isSelected:)` |
| 自绘浮层行 | 悬停即高亮（与键盘选中同一态） | `menuHighlightFill` | `.popoverRowSurface(isSelected:)` |
| Liquid Glass 按钮 / 输入胶囊 | 不自绘悬停，只用 `.glassEffect(.regular.interactive())` 的按下反馈 | — | — |
| 媒体 / 文件卡片 | 描边换成 `hoverBorder`，按需浮现操作图标 | — | `.hairlineBorder(color:)` |
| 系统控件 | 系统自带 | 系统自带 | — |

禁用沿用系统表现（禁用时不显示悬停）；键盘焦点用系统焦点环（App 强调色 = 品牌色）。

### 3.3 平台约定

- **Mac**：长列表用 `NSTableView` 承载 SwiftUI 行；菜单一律用原生 `NSMenu`；浮层用 `.anchoredPanel`；窗口滚动边缘柔化用 `EdgeFade`。
- **iOS**：独立页面以 Apple 自家 App 为准；项目列表与原生分组表单（`Form` / `.insetGrouped`）保持系统分组灰底；通栏 `.plain` 列表（对话、搜索结果）用 `.scrollContentBackground(.hidden)` + `.background(DS.Surface.pageBackground)` + 行 `.listRowBackground(...)`。
- **Liquid Glass**：输入框 `+` 按钮与输入胶囊不放进同一个 `GlassEffectContainer`；浮层修饰符不挂在容器里面。
