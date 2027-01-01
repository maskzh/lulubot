import LuluBotCore
import SwiftUI
#if canImport(AppKit)
import AppKit
#endif
#if canImport(UIKit)
import UIKit
#endif

// Mac 与 iOS 共用的一套设计规范：品牌色、间距、圆角、描边、动效与语义色（见 AGENTS.md 第 2 节）

// MARK: - 品牌主题

/// 全局品牌色定义（克制的焦糖色）：仅用于主要 CTA、选中指示、品牌徽标、光标与用户消息轻底色，不污染中性玻璃控件
public enum BrandTheme {
    /// 品牌主色：鹿皮焦糖色（与应用图标底色同源，白字按钮上保持可读对比度）
    /// 数值来自 `BrandPalette`（与 AppBundle/Assets.xcassets 的 AccentColor 一致）
    public static let accent = Color(.sRGB, red: BrandPalette.accentRed, green: BrandPalette.accentGreen, blue: BrandPalette.accentBlue)

    /// 品牌色实心底上的前景色（用户气泡文字、首字头像文字）
    public static let onAccent: Color = .white
    /// 用户消息气泡：实心品牌色
    public static let userBubbleFill = accent
    /// 浅品牌色底：页签选中、Lead / 负责人身份标签底衬、选中与激活态（与系统带色按钮底色一致）。
    /// 用系统分级样式从品牌色派生（与系统带色按钮底色同一算法），随浅色 / 深色外观自动适配
    public static let subtleTintFill = AnyShapeStyle(accent.quaternary)
    /// 列表 / 浮动菜单行选中底：按外观取不同系统分级——浅色用 quaternary，
    /// 深色背景本身暗，同样透明度辨识度过低，改用 tertiary
    public static let selectionTintFill = AnyShapeStyle(SelectionTintStyle())
    /// 输入框聚焦描边（系统分级样式派生，与系统聚焦环同为半透明强调色）
    public static let focusRing = AnyShapeStyle(accent.secondary)
    /// 卡片图表的系列配色：首个系列用品牌色，其余取与之协调的系统色（系统色自动适配深色外观；避开与品牌焦糖撞色的橙色）
    public static let chartPalette: [Color] = [accent, .teal, .indigo, .blue, .pink, .mint, .gray]
}

/// 列表选中底的外观自适应样式（见 BrandTheme.selectionTintFill）
public struct SelectionTintStyle: ShapeStyle {
    public func resolve(in environment: EnvironmentValues) -> AnyShapeStyle {
        environment.colorScheme == .dark
            ? AnyShapeStyle(BrandTheme.accent.tertiary)
            : AnyShapeStyle(BrandTheme.accent.quaternary)
    }
}

/// 代码块与表格表头的浅灰底色（不依赖 .quinary，避免在 iOS List 单元格内被系统抬升变深）
private struct BlockFillStyle: ShapeStyle {
    /// 浅色外观不透明度
    private static let lightOpacity: Double = 0.035
    /// 深色外观不透明度
    private static let darkOpacity: Double = 0.06

    func resolve(in environment: EnvironmentValues) -> AnyShapeStyle {
        environment.colorScheme == .dark
            ? AnyShapeStyle(Color.white.opacity(Self.darkOpacity))
            : AnyShapeStyle(Color.primary.opacity(Self.lightOpacity))
    }
}

// MARK: - 统一设计系统 Token（对齐 Liquid Glass 与同心圆角规范）

/// 令牌一律按 Mac 点数书写，iOS 在这里统一乘平台倍率（ChatFontSize.platformScale）并四舍五入取整；
/// 组件只引用 DS 令牌，不直接写尺寸数字、也不乘倍率（见 AGENTS.md 第 2 节）
private func pt(_ macPoints: CGFloat) -> CGFloat {
    let scale = ChatFontSize.platformScale
    guard scale != 1 else { return macPoints }
    return (macPoints * scale).rounded()
}

public enum DS {
    /// 状态语义色（对齐 Apple HIG：只用系统色，自动适配明暗与增强对比度；进行中用品牌色，红 = 错误 / 破坏 / 通知，橙 = 警告 / 需要注意，绿 = 成功 / 在线，蓝 = 提示信息）
    public enum StatusColor {
        /// 工作中 / 执行中 / 运行中：品牌色（Bot 正在推进你的任务，与品牌色「推进」语义一致；配呼吸动画，绿色留给「可用 / 成功」）
        public static let working: Color = BrandTheme.accent
        /// 阻塞等待用户处理或告警：橙色
        public static let blocked: Color = .orange
        /// 失败 / 异常：红色
        public static let error: Color = .red
        /// 空闲 / 在线可用：系统绿（静态圆点）
        public static let idle: Color = .green
        /// 离线 / 未启动：次要文字灰
        public static let offline: Color = .secondary
        /// 成功 / 已连接 / 已完成：系统绿
        public static let success: Color = .green
        /// 首次连接中（转圈等待）：中性灰，与「已连接」绿、「断开 / 重连中」橙、「失败」红区分
        public static let connecting: Color = .secondary
        /// 可恢复的警告（保存 / 测试失败提示、未找到 Agent、需要授权、谨慎操作）：系统橙
        public static let warning: Color = .orange
        /// 提示信息（登录 / 认证类引导）：系统蓝
        public static let info: Color = .blue
        /// 破坏性操作的图标与文字（删除、取消录音）；系统按钮与菜单优先用 `role: .destructive`
        public static let destructive: Color = .red
        /// 通知数量角标底色（对齐系统 App 图标角标）：系统红
        public static let notificationBadge: Color = .red
        /// 状态色浅底（警示图标圆底、告警角标）：用系统分级 `.quaternary` 从状态色派生，与品牌 `subtleTintFill` 同一算法
        public static func tintFill(_ color: Color) -> AnyShapeStyle { AnyShapeStyle(color.quaternary) }
        /// 正在录音指示（对齐系统录音红点）：系统红
        public static let recording: Color = .red
        /// Lead 星标渐变（仿 ⭐ emoji 上浅下深的金黄，不用品牌色）：上端
        public static let leadStarTop = Color(.sRGB, red: 1.0, green: 0.85, blue: 0.2)
        /// Lead 星标渐变下端
        public static let leadStarBottom = Color(.sRGB, red: 1.0, green: 0.68, blue: 0.0)
    }

    /// 连续圆角阶梯（所有圆角均使用 `.continuous` 曲率，满足外圆角 = 内圆角 + 内边距的同心关系）
    public enum Radius {
        /// 键帽、微标签
        public static let xs: CGFloat = pt(6)
        /// 代码块、表格、快捷键槽位、问卷选项行
        public static let sm: CGFloat = pt(8)
        /// 浮动菜单项行（与 popover 16pt - padding 6pt = 10pt 严格同心）
        public static let md: CGFloat = pt(10)
        /// 卡片、紧凑图片、快捷键分组、拖拽高亮框
        public static let lg: CGFloat = pt(12)
        /// 单图 / 视频卡片
        public static let xl: CGFloat = pt(14)
        /// 大卡片外框（A2UI 内联卡片等）；浮动菜单外框见 `DS.Popover.cornerRadius`
        public static let xxl: CGFloat = pt(16)
        /// 覆盖输入框的授权 / 提问浮动面板（16pt 内边距 + 内部 4pt 圆角元素保持视觉同心）
        public static let panel: CGFloat = pt(20)
        /// 用户对话气泡（与单行 36pt 输入框胶囊严格同曲率 18pt）
        public static let bubble: CGFloat = Control.capsuleHeight / 2
    }

    /// 统一间距阶梯（4pt 主基准，辅以微调 2pt / 6pt / 10pt）
    public enum Spacing {
        public static let xxs: CGFloat = pt(2)
        public static let xs: CGFloat = pt(4)
        public static let sm: CGFloat = pt(6)
        public static let md: CGFloat = pt(8)
        public static let lg: CGFloat = pt(10)
        public static let xl: CGFloat = pt(12)
        public static let xxl: CGFloat = pt(16)
        public static let section: CGFloat = pt(20)
        /// 大留白（iOS 浮层垂直内边距等）
        public static let xxxl: CGFloat = pt(24)
    }

    /// 对话流块间距档位（只由 `TranscriptSpacing.gap` 使用；组件自身不带外边距）
    public enum TranscriptGap {
        /// T0 块内：引用→正文、来源标签→正文、分段、正文→附件 / Artifact / 挂载卡片、思考中→子代理
        public static let block: CGFloat = Spacing.lg
        /// T1 同一发言人连续：主消息→追发、post→思考中、用户→失败 / 停止状态行
        public static let sameSpeaker: CGFloat = Spacing.sm
        /// post 之后接 post 或正式回复：空出约一行正文高度
        public static let afterPost: CGFloat = Spacing.xxl
        /// T2 消息之间统一间距：换发言人、跨任务边界（不再区分任务 / 轮次边界）
        public static let speakerChange: CGFloat = Spacing.xxl
        /// T3 分隔：时间分隔、新话题分割线上下各留同样的距离
        public static let divider: CGFloat = Spacing.xxl
        /// 列表顶部到第一块的留白
        public static let listTop: CGFloat = Spacing.xl
        /// 列表最后一块到输入框的留白：与消息间距同档
        public static let listBottom: CGFloat = speakerChange
    }

    /// 头像直径阶梯
    public enum Avatar {
        /// 引用胶囊、浮层里的发送方
        public static let xs: CGFloat = pt(16)
        /// 对话行内的小头像
        public static let sm: CGFloat = pt(20)
        /// 对话页顶部胶囊
        public static let md: CGFloat = pt(24)
        /// 对话内大号头像
        public static let lg: CGFloat = pt(28)
        /// 项目会话行、搜索/归档列表与快捷方式（Mac 36pt / iOS 44pt）
        public static let xl: CGFloat = pt(36)
        /// 首页 / 侧栏 Bot 对话列表大头像（Mac 39pt / iOS 48pt，双端与标题严格保持 3.00× 比例）
        public static let chatList: CGFloat = pt(39)
        /// Mac Bot 详情页 Sheet 头部头像（Mac 48pt / iOS 59pt）
        public static let sheet: CGFloat = pt(48)
        /// 空对话页居中大头像（Mac 56pt / iOS 69pt）
        public static let empty: CGFloat = pt(56)
        /// iOS 会话详情页顶部大头像（iOS 108pt）
        public static let detail: CGFloat = pt(88)
        /// 叠放成员头像之间的卡片底色描边宽度（防止头像粘连并透出卡片底）
        public static let stackedRimWidth: CGFloat = pt(1.5)
        /// 原生菜单项成员头像直径（Mac 18pt、iOS 24pt，与各端菜单行高相称）
        #if os(iOS)
        public static let menuSide: CGFloat = 24
        #else
        public static let menuSide: CGFloat = 18
        #endif
        /// 原生菜单项成员头像画布安全留白（Mac 1pt、iOS 2pt，为金星与鹿角外探留出空间，普通成员与 Lead 同画布保持圆心一致）
        #if os(iOS)
        public static let menuCanvasInset: CGFloat = 2
        #else
        public static let menuCanvasInset: CGFloat = 1
        #endif
    }

    /// 固定点数字号阶梯：仅用于需要精确字号的紧凑元素（卡片、角标），其余一律用系统语义字号
    public enum FontSize {
        /// 极紧凑行内状态圆点字号（元信息行里的「工作中」小圆点，略小于正文避免喧宾夺主）
        public static let xxs: CGFloat = pt(7.5)
        /// 叠放头像组溢出计数（+N）字号，小巧舒展适配正圆
        public static let avatarOverflow: CGFloat = pt(9)
        /// 角标、说明与卡片副标题（原 11.5 档已并入：iOS 换算后两档同为 14pt）
        public static let xs: CGFloat = pt(11)
        public static let md: CGFloat = pt(12.5)
        public static let base: CGFloat = pt(13)
        public static let lg: CGFloat = pt(14)
        public static let xl: CGFloat = pt(16)
    }

    /// 布局尺寸：内容宽高上限与少量专用元素尺寸
    public enum Layout {
        /// 引用胶囊、系统提示胶囊的最大宽度，避免长文案铺满整行
        public static let capsuleMaxWidth: CGFloat = pt(480)
        /// 通用内容最大宽度（macOS 360pt；iOS 收敛至 340pt，保证小于全系 iPhone 可用屏宽，避免测高后被压窄二次折行吃掉上下留白）
        #if os(iOS)
        public static let popoverWidth: CGFloat = pt(276)
        #else
        public static let popoverWidth: CGFloat = pt(360)
        #endif
        /// Mac Sheet 与父窗口边缘保留的最小安全边距
        public static let sheetParentMargin: CGFloat = pt(16)
        /// Mac Sheet 高度相对父窗口内容高度的比例
        public static let sheetHeightRatio: CGFloat = 0.82
        /// Mac Sheet 在大窗口下的高度上限，避免超大屏顶天立地
        public static let sheetMaxHeight: CGFloat = pt(780)
        /// 阅读 / 详情档 Sheet 宽度占父窗口宽度的比例
        public static let detailSheetWidthRatio: CGFloat = 0.64
        /// 阅读 / 详情档 Sheet 最小宽度
        public static let detailSheetMinWidth: CGFloat = pt(440)
        /// 阅读 / 详情档 Sheet 最大宽度（对齐聊天阅读区最大宽度）
        public static let detailSheetMaxWidth: CGFloat = pt(720)
        /// 阅读 / 详情档 Sheet 最小高度（仅作高度上限下限，短内容仍保持自然紧凑）
        public static let detailSheetMinHeight: CGFloat = pt(360)
        /// 表单 / 信息档 Sheet 宽度占父窗口宽度的比例
        public static let formSheetWidthRatio: CGFloat = 0.58
        /// 表单 / 信息档 Sheet 最小宽度
        public static let formSheetMinWidth: CGFloat = pt(460)
        /// 表单 / 信息档 Sheet 最大宽度
        public static let formSheetMaxWidth: CGFloat = pt(640)
        /// 表单 / 信息档 Sheet 最小高度
        public static let formSheetMinHeight: CGFloat = pt(440)
        /// 紧凑对话框档 Sheet 宽度占父窗口宽度的比例
        public static let compactSheetWidthRatio: CGFloat = 0.48
        /// 紧凑对话框档 Sheet 最小宽度
        public static let compactSheetMinWidth: CGFloat = pt(420)
        /// 紧凑对话框档 Sheet 最大宽度
        public static let compactSheetMaxWidth: CGFloat = pt(520)
        /// 紧凑对话框档 Sheet 最小高度
        public static let compactSheetMinHeight: CGFloat = pt(320)
        /// 输入框 `@` 菜单最大宽度
        public static let mentionMenuWidth: CGFloat = pt(316)
        /// 输入框 `@` 菜单最大高度，超出滚动
        public static let mentionMenuMaxHeight: CGFloat = pt(360)
        /// 交互卡片最小宽度
        public static let cardMinWidth: CGFloat = pt(260)
        /// 交互卡片最大宽度
        public static let cardMaxWidth: CGFloat = pt(460)
        /// 对话内原生 Artifact 作品卡片最大宽度（Mac 收敛至紧凑卡片；iOS 不设上限，铺满对话流可用宽度）
        #if os(iOS)
        public static let artifactCardMaxWidth: CGFloat = .infinity
        #else
        public static let artifactCardMaxWidth: CGFloat = pt(300)
        #endif
        /// 交互卡片里图表的绘图区高度
        public static let chartHeight: CGFloat = pt(180)
        /// 表单左侧固定标签列宽（IM 配置「状态」等短标签）
        public static let formLabelWidth: CGFloat = pt(48)
        /// Markdown 与 A2UI 表格单元格最小宽度
        public static let tableCellMinWidth: CGFloat = pt(60)
        /// Markdown 与 A2UI 表格单元格最大宽度（macOS 320pt；iOS 收敛至 300pt，小于 375pt iPhone 整屏宽）
        #if os(iOS)
        public static let tableCellMaxWidth: CGFloat = pt(244)
        #else
        public static let tableCellMaxWidth: CGFloat = pt(320)
        #endif
        /// Markdown 代码块标题栏高度
        public static let codeHeaderHeight: CGFloat = pt(26)
        /// Markdown 引用块左侧竖条宽度
        public static let quoteBarWidth: CGFloat = pt(3)
        /// Markdown 有序列表序号列宽（容纳两位数序号与句点）
        public static let orderedMarkerWidth: CGFloat = pt(22)
        /// Markdown 无序列表与任务列表标记列宽
        public static let bulletMarkerWidth: CGFloat = pt(14)
        /// 消息图片最大宽度（macOS 360pt；iOS 收敛至 340pt，保证固定宽横图不超过全系 iPhone 可用屏宽）
        #if os(iOS)
        public static let imageMaxWidth: CGFloat = pt(276)
        #else
        public static let imageMaxWidth: CGFloat = pt(360)
        #endif
        /// 消息图片最大高度
        public static let imageMaxHeight: CGFloat = pt(260)
        /// 图片下载完成前的占位高度
        public static let imagePlaceholderHeight: CGFloat = pt(120)
        /// 音频 / 文件附件卡片宽度（iOS 收敛，保证小于全系 iPhone 可用屏宽）
        #if os(iOS)
        public static let mediaCardWidth: CGFloat = pt(264)
        #else
        public static let mediaCardWidth: CGFloat = pt(272)
        #endif
        /// 附件多图时每张方形缩略图的边长
        public static let attachmentThumbSize: CGFloat = pt(132)
        /// 附件单图最大宽度
        public static let attachmentImageMaxWidth: CGFloat = pt(280)
        /// 附件单图最大高度
        public static let attachmentImageMaxHeight: CGFloat = pt(210)
        /// 附件单图尺寸未知时的占位宽度
        public static let attachmentImagePlaceholderWidth: CGFloat = pt(200)
        /// 文件附件卡片固定宽度（双端单行横向滚动：Mac 220pt 宽窗放 3 张、默认窗 2 张 + 露头；iOS 222pt 展示 1 张 + 露头）
        #if os(iOS)
        public static let fileCardWidth: CGFloat = pt(180)
        #else
        public static let fileCardWidth: CGFloat = pt(220)
        #endif
        /// 文件卡片图标边长
        public static let fileIconSize: CGFloat = pt(30)
        /// 文件卡片下载进度环直径（比图标小一圈，居中放在图标位里，切换时卡片不抖动）
        public static let fileDownloadRingSize: CGFloat = pt(22)
        /// 思考 / 进度指示行高
        public static let indicatorRowHeight: CGFloat = pt(24)
        /// 进度条宽度
        public static let progressBarWidth: CGFloat = pt(44)
        /// 移动端顶栏下方轻提示的顶部偏移（避开标准导航栏与顶栏头像胶囊，再留出视觉间距）
        public static let toastTopOffset: CGFloat = Control.capsuleHeight + Spacing.xxl
        /// 语音输入音量波形：单根竖条宽度
        public static let voiceWaveBarWidth: CGFloat = pt(3)
        /// 语音输入音量波形：竖条最低高度（静音时）
        public static let voiceWaveMinHeight: CGFloat = pt(3)
        /// 语音输入音量波形：竖条最高高度
        public static let voiceWaveMaxHeight: CGFloat = pt(18)
        /// 语音输入音量波形：显示最近多少次音量（根数）
        public static let voiceWaveBarCount = 24

        /// 图片按原始像素的显示尺寸：小图不放大、大图等比收进上限（像素按平台倍率换算成点）
        public static func imageDisplaySize(pixelSize: CGSize) -> CGSize {
            ImagePixelSize.fitSize(
                pixelSize: CGSize(width: pt(pixelSize.width), height: pt(pixelSize.height)),
                maxWidth: imageMaxWidth,
                maxHeight: imageMaxHeight
            )
        }
    }

    /// 对话气泡（用户消息、回复、正在输入）
    public enum Bubble {
        /// 气泡内容水平内边距
        public static let horizontalPadding: CGFloat = pt(13)
        /// 气泡内容垂直内边距
        public static let verticalPadding: CGFloat = pt(9)
        /// 用户消息气泡左侧最小留白：等于「+」按钮直径与间距之和，使最长用户气泡严格与输入框本体等宽对齐
        public static let userLeadingInset: CGFloat = Control.capsuleHeight + Control.composerAddButtonSpacing
        /// 正在输入的圆点直径
        public static let typingDotSize: CGFloat = pt(7)
    }

    /// 细描边与焦点环规范
    public enum Stroke {
        public static let thin: CGFloat = 0.5
        public static let hairline: CGFloat = 0.75
        public static let focus: CGFloat = 1.5
        public static let selectionRing: CGFloat = 2
        public static let dropRing: CGFloat = 3
        /// 卡片内分割线线宽（Header 与正文、并列列之间）
        public static let dividerWidth: CGFloat = 1

        /// 浅细描边不透明度（SwiftUI 与 UIKit 同源复用）
        public static let subtleBorderOpacity: Double = 0.10
        public static let subtleBorder: Color = .primary.opacity(subtleBorderOpacity)
        /// 侧栏专用淡分割线：只比纯色侧栏底色微弱一层呼吸感，浅 / 深色自适应
        public static let sidebarSeparator: Color = divider
        /// 极淡分割线（卡片 Header 与正文之间、侧栏分割）：灰阶描边最浅一档
        public static let divider: Color = .primary.opacity(0.06)
        public static let controlBorder: Color = .primary.opacity(0.12)
        public static let hoverBorder: Color = .primary.opacity(0.22)
    }

    /// 列表左右滑（Swipe Actions）抽屉背景色：唯一数据源；破坏性删除走系统 `role: .destructive`，不在此重复定义红色
    public enum SwipeAction {
        /// 主操作：置顶、立即执行
        public static let primary: Color = BrandTheme.accent
        /// 状态切换：暂停 / 启用（靛蓝，避开右滑主操作的品牌焦糖色）
        public static let toggle: Color = .indigo
        /// 中性操作：取消置顶、重命名、完成 / 关闭会话
        public static let neutral: Color = .gray
    }

    /// 表面高亮底色（遵循 macOS 27 Liquid Glass 轻半透明中性选态）
    public enum Surface {
        /// 全局页面底色的浅色值：纯白 sRGB #FFFFFF，与 emoji 头像 8% 黑灰底搭配最和谐
        private static let pageBackgroundLight = InlineTokenRGBA(1, 1, 1, 1)
        /// 纯色侧栏底色的浅色值：柔和浅灰，与主区 #FFFFFF 形成克制层级
        private static let sidebarBackgroundLight = InlineTokenRGBA(243.0 / 255.0, 243.0 / 255.0, 245.0 / 255.0, 1)
        /// 纯色侧栏底色的深色值：不透明深灰，与主区自然分层
        private static let sidebarBackgroundDark = InlineTokenRGBA(0.145, 0.145, 0.153, 1)
        /// 全局页面底色：浅色为 sRGB #FFFFFF，深色自动回退原生系统背景（iOS systemBackground / macOS windowBackgroundColor）
        public static let pageBackground: Color = {
            #if canImport(UIKit)
            Color(uiColor: pageBackgroundUIColor)
            #elseif canImport(AppKit)
            Color(nsColor: pageBackgroundNSColor)
            #else
            Color(red: pageBackgroundLight.red, green: pageBackgroundLight.green, blue: pageBackgroundLight.blue, opacity: pageBackgroundLight.alpha)
            #endif
        }()
        /// 不透明纯色侧栏底色：浅色柔和浅灰与主区 #FFFFFF 形成克制层级，深色不透明深灰与主区自然分层
        public static let sidebarBackground: Color = dynamicColor(
            light: sidebarBackgroundLight,
            dark: sidebarBackgroundDark
        )
        /// 列表分组块底色（iOS 项目树项目头）：中档 `.fill.tertiary`，与系统 Tab Bar 选中胶囊同一灰阶（浅色叠白底约 #EFEFEF）；
        /// 吸顶时需先铺页面底色再叠本色，保证不透出下方滚动内容
        public static let groupHeaderFill = AnyShapeStyle(.fill.tertiary)
        /// 项目方块图标底色：深档 `.fill.secondary`，嵌在中档分组块里时按嵌套规则往深走一档
        public static let projectTileFill = AnyShapeStyle(.fill.secondary)
        /// 侧栏列表选中态底色（系统中性灰，明暗自适应，不叠品牌暖色）
        public static let sidebarSelectionFill = AnyShapeStyle(.fill.secondary)
        /// 侧栏顶部三段切换器外轨底色（不透明中性灰，浮动于滚动列表之上不透底）
        public static let sidebarSegmentTrackFill: Color = dynamicColor(
            light: InlineTokenRGBA(232.0 / 255.0, 232.0 / 255.0, 235.0 / 255.0, 1),
            dark: InlineTokenRGBA(0.196, 0.196, 0.204, 1)
        )
        /// 侧栏顶部三段切换器选中胶囊底色（浅色抬起纯白、深色抬起不透明中性灰，对齐系统原生分段控件）
        public static let sidebarSegmentFill: Color = dynamicColor(
            light: InlineTokenRGBA(1, 1, 1, 1),
            dark: InlineTokenRGBA(0.294, 0.294, 0.306, 1)
        )
        /// 浮动菜单行高亮（新建 Bot、⌘K、+、@）：中性浅灰，删除行也一样
        public static let menuHighlightFill = AnyShapeStyle(.fill.tertiary)
        public static let tabPillFill = BrandTheme.subtleTintFill
        /// 可点击元素悬停浅底（整行、胶囊、标签、头像）：中性浅灰，与侧栏悬停统一
        public static let hoverFill = AnyShapeStyle(.fill.quaternary)
        /// 图标按钮悬停浅底：中性灰，同系统图标按钮
        public static let iconHoverFill = AnyShapeStyle(.fill.tertiary)
        /// 信息类徽标底色（定时任务数、子代理数、多话题数默认态、类型图标等）：中性浅灰，不占用品牌色
        public static let infoBadgeFill = AnyShapeStyle(.fill.tertiary)
        /// 内容内静态浅容器底色（等待处理选项行、子 Agent 面板、文件卡片、快捷指令、输入框内搜索等）：中性浅灰，与悬停同档
        public static let subtleFill = AnyShapeStyle(.fill.quaternary)
        #if canImport(UIKit)
        /// `subtleFill` 的 UIKit 版本（原生文件卡片等 UIView 用，与 SwiftUI `.fill.quaternary` 同源）
        public static let subtleFillUIColor: UIColor = .quaternarySystemFill
        #endif
        /// 加载占位与骨架底色（图片 / 媒体未就绪、制品骨架卡）：中性灰，与信息徽标同档
        public static let placeholderFill = AnyShapeStyle(.fill.tertiary)
        /// 按下态叠加底色（分段控件按住等）：中性灰，与图标按钮悬停同档
        public static let pressedFill = AnyShapeStyle(.fill.tertiary)
        /// 压在图片 / 视频封面上的深色蒙层（角标、时长、悬停打开图标），明暗外观一致
        public static let mediaScrim: Color = .black.opacity(0.55)
        /// 卡片内输入框底色的浅色值：在浅灰卡面上抬起的半透明白
        private static let fieldFillLight = InlineTokenRGBA(1, 1, 1, 0.76)
        /// 卡片内输入框底色的深色值：在深色卡面上微微抬亮
        private static let fieldFillDark = InlineTokenRGBA(1, 1, 1, 0.055)
        /// 卡片内输入框底色（A2UI 文本框等）：浅色抬起半透明白，深色微抬亮
        public static let fieldFill: Color = dynamicColor(light: fieldFillLight, dark: fieldFillDark)
        /// 代码块与 Markdown 表格表头浅灰底色（Mac / iOS List 内明暗一致）；也用于内容内卡片底（A2UI 卡片、配置面板、引导检测区）
        public static let blockFill = AnyShapeStyle(BlockFillStyle())
        /// Emoji 头像浅色外观的中性灰圆底色值（非 vibrant，避免在 Liquid Glass 与 popover 上被压黑）
        private static let avatarNeutralLight = InlineTokenRGBA(0, 0, 0, 0.08)
        /// Emoji 头像深色外观的中性灰圆底色值（非 vibrant，保证侧栏、玻璃胶囊与 popover 上一致）
        private static let avatarNeutralDark = InlineTokenRGBA(1, 1, 1, 0.14)
        /// Emoji 头像中性灰圆底（普通动态 RGBA 色，不受系统 vibrant 混合影响），统一用 `AvatarNeutralCircle`
        public static let avatarNeutralFill: Color = dynamicColor(light: avatarNeutralLight, dark: avatarNeutralDark)
        /// 图标方块中性灰底（服务器图标等）：浅色 8% 黑、深色 14% 白，非 vibrant
        public static let iconTileFill: Color = dynamicColor(
            light: InlineTokenRGBA(0, 0, 0, 0.08),
            dark: InlineTokenRGBA(1, 1, 1, 0.14)
        )
        /// 制品卡片封面占位底色（等效 iOS 的 secondarySystemBackground：浅色 systemGray6、深色 #1C1C1E）
        public static let artifactCoverFill = dynamicColor(
            light: InlineTokenRGBA(0.949, 0.949, 0.969, 1),
            dark: InlineTokenRGBA(0.110, 0.110, 0.118, 1)
        )
        /// 原生分组列表卡片底色的浅色值（对齐 iOS .insetGrouped 纯白卡片）
        private static let groupedCardLight = InlineTokenRGBA(1, 1, 1, 1)
        /// 原生分组列表卡片底色的深色值（对齐 iOS .insetGrouped 深色 #1C1C1E 卡片）
        private static let groupedCardDark = InlineTokenRGBA(0.110, 0.110, 0.118, 1)
        /// 原生分组列表卡片按压态的浅色值（纯白卡面上的极轻柔和灰，避免系统默认重灰选态过沉）
        private static let groupedCardPressedLight = InlineTokenRGBA(0.957, 0.957, 0.965, 1)
        /// 原生分组列表卡片按压态的深色值（#1C1C1E 卡面上的轻微抬亮）
        private static let groupedCardPressedDark = InlineTokenRGBA(0.149, 0.149, 0.161, 1)
        /// 原生分组列表卡片底色（对齐 iOS .insetGrouped 的卡片：浅色白、深色 #1C1C1E）
        public static let groupedCardBackground = dynamicColor(
            light: groupedCardLight,
            dark: groupedCardDark
        )
        /// 制品卡片角标底色（等效 iOS 的 systemBackground 88% 不透明：浅色白、深色黑）
        public static let artifactBadgeFill = dynamicColor(
            light: InlineTokenRGBA(1, 1, 1, 0.88),
            dark: InlineTokenRGBA(0, 0, 0, 0.88)
        )
        /// 漂浮轻提示与通知玻璃内衬雾化色（浅色模式）：柔化底层正文锐利字形，提升文字可读性
        private static let floatingGlassScrimLight = InlineTokenRGBA(1, 1, 1, 0.58)
        /// 漂浮轻提示与通知玻璃内衬雾化色（深色模式）：压低下方浅色正文穿透，保留玻璃通透感
        private static let floatingGlassScrimDark = InlineTokenRGBA(0.10, 0.10, 0.12, 0.64)
        /// 漂浮轻提示与通知的玻璃着色（浅色模式）
        private static let floatingGlassTintLight = InlineTokenRGBA(1, 1, 1, 0.45)
        /// 漂浮轻提示与通知的玻璃着色（深色模式）
        private static let floatingGlassTintDark = InlineTokenRGBA(0.14, 0.14, 0.16, 0.52)
        /// 漂浮轻提示与通知玻璃描边（浅色模式）
        private static let floatingGlassRimLight = InlineTokenRGBA(0, 0, 0, 0.08)
        /// 漂浮轻提示与通知玻璃描边（深色模式）
        private static let floatingGlassRimDark = InlineTokenRGBA(1, 1, 1, 0.14)
        /// 漂浮轻提示与通知的投影色（浅色模式）
        private static let floatingGlassShadowLight = InlineTokenRGBA(0, 0, 0, 0.10)
        /// 漂浮轻提示与通知的投影色（深色模式）
        private static let floatingGlassShadowDark = InlineTokenRGBA(0, 0, 0, 0.36)
        /// 漂浮轻提示与通知的投影模糊半径
        public static let floatingGlassShadowRadius: CGFloat = pt(10)
        /// 漂浮轻提示与通知的投影垂直偏移
        public static let floatingGlassShadowY: CGFloat = pt(4)
        /// 漂浮轻提示与通知玻璃内衬雾化色（自适应明暗外观）
        public static let floatingGlassScrim: Color = dynamicColor(light: floatingGlassScrimLight, dark: floatingGlassScrimDark)
        /// 漂浮轻提示与通知的玻璃着色（自适应明暗外观）
        public static let floatingGlassTint: Color = dynamicColor(light: floatingGlassTintLight, dark: floatingGlassTintDark)
        /// 漂浮轻提示与通知玻璃描边色（自适应明暗外观）
        public static let floatingGlassRim: Color = dynamicColor(light: floatingGlassRimLight, dark: floatingGlassRimDark)
        /// 漂浮轻提示与通知玻璃投影色（自适应明暗外观）
        public static let floatingGlassShadow: Color = dynamicColor(light: floatingGlassShadowLight, dark: floatingGlassShadowDark)

        private static func dynamicColor(light: InlineTokenRGBA, dark: InlineTokenRGBA) -> Color {
            #if canImport(UIKit)
            Color(uiColor: SemanticColor.makeDynamicUIColor(light: light, dark: dark))
            #elseif canImport(AppKit)
            Color(nsColor: SemanticColor.makeDynamicNSColor(light: light, dark: dark))
            #else
            Color(red: light.red, green: light.green, blue: light.blue, opacity: light.alpha)
            #endif
        }
    }

    /// 标准动效曲线（搭配 `resolve(_:reduceMotion:)` 完整尊重系统「减弱动态效果」）
    public enum Motion {
        public static let quick: Animation = .snappy(duration: 0.18)
        public static let standard: Animation = .snappy(duration: 0.22)
        public static let popover: Animation = .spring(response: 0.28, dampingFraction: 0.8)
        public static let morph: Animation = .spring(response: 0.32, dampingFraction: 0.68)
        /// 悬停反馈的短淡入淡出
        public static let hover: Animation = .easeOut(duration: 0.12)
        /// 引用跳转高亮的淡出总时长（秒）：Mac 与 iOS 统一
        public static let jumpFlashDuration: TimeInterval = 0.9
        /// 引用跳转高亮淡出动画（双端统一时长与曲线）
        public static let jumpFlash: Animation = .easeOut(duration: jumpFlashDuration)

        public static func resolve(_ animation: Animation, reduceMotion: Bool) -> Animation {
            reduceMotion ? .easeInOut(duration: 0.15) : animation
        }
    }

    /// 排版辅助规范（一律基于系统语义字号，自动响应 macOS 字体大小设置）
    public enum Typography {
        /// 快捷键键帽与菜单快捷键统一使用 SF Pro 等宽数字（避免 SF Mono 拉伸符号）
        public static let shortcut: Font = .system(.subheadline, design: .default, weight: .medium).monospacedDigit()
        public static let shortcutTracking: CGFloat = 0.35
        public static let sectionHeader: Font = .subheadline.weight(.semibold)
        /// 列表顶层 / 分组标题（Bot 名、项目名、无父级的条目标题）：系统 headline（semibold）
        public static let listTitle: Font = .headline
        /// 嵌套在分组下的条目标题（项目树里的会话）：系统 body 常规字重，靠字重与上一级拉开层级
        public static let listItemTitle: Font = .body
        /// 嵌套条目有未读时的标题：body 升为 semibold，用字重而不是颜色表达「有新内容」
        public static let listItemTitleUnread: Font = .body.weight(.semibold)
        /// 列表元信息（时间、摘要、第二行）：系统 subheadline，配 `.secondary`
        public static let listMeta: Font = .subheadline
        /// 正文行距（Markdown、卡片正文、纯文本回复）
        public static let lineSpacing: CGFloat = pt(3)
        /// 代码块行距
        public static let codeLineSpacing: CGFloat = pt(2)
        /// 单行紧凑元信息在窄屏或多段并存时的最小缩放比例（缩放后仍放不下才截断）
        public static let compactMetaMinimumScale: CGFloat = 0.75
    }

    /// 所有浮动菜单（`+`、`@`、`⌘K`、侧栏新建 Bot）共享的同心几何规范
    public enum Popover {
        /// 浮层外框圆角：对齐各端原生菜单（iOS 27 UIMenu 实测约 34pt，macOS 27 NSMenu 实测约 12pt）
        #if os(iOS)
        public static let cornerRadius: CGFloat = 34
        #else
        public static let cornerRadius: CGFloat = 12
        #endif
        /// 外圆角减去内边距，保证双端数学严格同心（Mac 12 - 6 = 6pt，iOS 34 - 7 = 27pt）
        public static let containerPadding: CGFloat = Spacing.sm
        public static let rowCornerRadius: CGFloat = cornerRadius - containerPadding
        public static let rowHorizontalPadding: CGFloat = Spacing.md
        public static let rowVerticalPadding: CGFloat = Spacing.sm
        public static let iconSize: CGFloat = Avatar.lg
        public static let iconTextSpacing: CGFloat = Spacing.lg
        /// 菜单外框与触发按钮之间的间距（双端所有菜单统一）
        public static let anchorSpacing: CGFloat = Spacing.md
        /// Mac 浮层仿系统菜单的柔和阴影：不透明度
        public static let shadowOpacity: Double = 0.16
        /// Mac 浮层阴影模糊半径
        public static let shadowRadius: CGFloat = 18
        /// Mac 浮层阴影向下偏移
        public static let shadowOffsetY: CGFloat = 8
        /// Mac 浮层窗口四周给阴影留的透明余量（需大于模糊半径 + 偏移）
        public static let shadowMargin: CGFloat = 40
    }

    /// 标准控件尺寸规范
    public enum Control {
        /// 项目「等你确认」橙点直径（项目名旁的静态提示点）
        public static let projectWaitingDotSize: CGFloat = pt(7)
        /// 名字旁 Agent 品牌标识图标边长（会话顶栏、侧栏 Bot 行、iOS 首页列表统一；略小于标题字高）
        public static let agentTagIconSize: CGFloat = pt(11.5)
        /// 设置页连接状态圆点直径（IM 渠道等）
        public static let statusDotSize: CGFloat = pt(7)
        /// 设置页权限行 / 说明行图标容器边长（图标居中，保证各行视觉等大、标题左对齐）
        public static let settingsIconBox: CGFloat = pt(24)
        /// 设置页 Agent 品牌图标尺寸
        public static let settingsAgentIconSize: CGFloat = pt(20)
        /// 设置页节点卡片圆形图标直径（远程访问 / 内置 Tailscale 节点，iOS 换算约 40pt）
        public static let nodeIconSize: CGFloat = pt(32)
        /// 玻璃小胶囊高度（输入框上方「正在读取选中内容」等状态胶囊）
        public static let statusCapsuleHeight: CGFloat = pt(26)
        /// 项目列表行「工作中」呼吸圆点直径（态势计数行首的状态点）
        public static let projectWorkingDotSize: CGFloat = pt(6)
        /// 顶部玻璃胶囊与底部输入框单行高度（严格等高）
        public static let capsuleHeight: CGFloat = pt(36)
        /// 顶栏会话胶囊左侧内边距（24pt 头像置入 36pt 胶囊：上/下/左均为 6pt，12 + 6 = 18 严格同心）
        public static let sessionHeaderLeadingPadding: CGFloat = (Control.capsuleHeight - Avatar.md) / 2
        /// 顶栏会话胶囊右侧内边距（配合内容自带尾距，为名称与状态徽标留出舒展边距）
        public static let sessionHeaderTrailingPadding: CGFloat = Spacing.lg
        /// 项目主页顶栏中部名称的最大宽度：超长项目名截断，胶囊不压到两侧按钮（iOS 约 172pt，留出返回与菜单按钮）
        public static let sessionHeaderTitleMaxWidth: CGFloat = pt(140)
        /// iOS 聊天页顶栏标题左右各预留的安全空间（覆盖系统按钮边距、玻璃圆按钮与呼吸间距，iOS 约 79pt）
        public static let sessionHeaderNavSideClearance: CGFloat = pt(64)
        /// 列表模型微标签的水平内边距
        public static let modelTagHorizontalPadding: CGFloat = pt(4)
        /// 列表模型微标签的垂直内边距
        public static let modelTagVerticalPadding: CGFloat = pt(1.5)
        /// 列表模型微标签内图标与文字间距
        public static let modelTagIconSpacing: CGFloat = pt(2.5)
        /// 思考等级仪表盘弧线与指针线宽（Mac 0.8pt，iOS 1pt）
        public static let effortGaugeStrokeWidth: CGFloat = pt(0.8)
        /// 输入区左侧「+」按钮与输入框本体之间的水平间距（双端共用，保证用户消息左留白与输入框精确对齐）
        public static let composerAddButtonSpacing: CGFloat = Spacing.md
        /// 行内小图标按钮（Bot 详情浮层、子 Agent 行、文件行等）的统一圆形热区直径
        public static let smallIconButtonSize: CGFloat = pt(22)
        /// 回复下方操作栏（拷贝、引用、时间）的图标按钮边长，也是操作栏高度
        public static let replyActionSize: CGFloat = pt(20)
        /// iOS 输入框文字相对胶囊左缘的缩进
        public static let composerTextInset: CGFloat = pt(14)
        /// 快捷键录制槽位尺寸
        public static let hotKeyMinWidth: CGFloat = pt(112)
        public static let hotKeyMaxWidth: CGFloat = pt(132)
        public static let hotKeyHeight: CGFloat = pt(26)
        /// Bot 信息浮层单行可编辑项（Agent、全局快捷键）的最小行高：取编辑态最高控件（快捷键槽位），切换编辑态不抖动
        public static let editableRowMinHeight: CGFloat = hotKeyHeight
        /// 输入框内发送/停止圆形按钮（26pt 置入 36pt 胶囊：上/下/右均为 5pt，13 + 5 = 18 严格同心）
        public static let composerButtonSize: CGFloat = pt(26)
        public static let composerButtonInset: CGFloat = (Control.capsuleHeight - composerButtonSize) / 2
        /// 顶部设置分页胶囊内单个标签尺寸（28pt 置入 36pt 胶囊：上/下/左右均为 4pt，14 + 4 = 18 严格同心）
        public static let tabItemWidth: CGFloat = pt(40)
        public static let tabItemHeight: CGFloat = pt(28)
        public static let tabBarHorizontalPadding: CGFloat = (Control.capsuleHeight - tabItemHeight) / 2
        /// 「回到底部」圆形玻璃按钮直径（比 36pt 输入区按钮小一号，视觉轻盈不抢焦点）
        public static let jumpToBottomSize: CGFloat = pt(28)
        /// 原消息引用等跳转行按钮的最小点击高度（Mac 28pt，iOS 34pt；靠 contentShape 外扩达到，不占布局）
        public static let disclosureMinHeight: CGFloat = pt(28)
        /// 折叠行右侧箭头图标的固定正方形边长（旋转 90° 时占位与重心保持恒定）
        public static let disclosureChevronSize: CGFloat = pt(12)
        /// 内联微胶囊标题字号（Mac 11pt，iOS 14pt，输入框与已发送气泡共用）
        public static let inlinePillFontSize: CGFloat = FontSize.xs
        /// 内联微胶囊图标字号（Mac 9.5pt，iOS 12pt，输入框与已发送气泡共用）
        public static let inlinePillIconSize: CGFloat = pt(9.5)
        /// 划词浮条里标签的最大宽度（气泡胶囊已改用共用度量，此值只剩浮条在用）
        public static let inlinePillMaxWidth: CGFloat = pt(216)
        /// 输入框最大高度（Mac 约 7 行 148pt，iOS 按倍率换算约 6 行后开启滚动）
        public static let composerMaxHeight: CGFloat = pt(148)
        /// 输入框内联微胶囊最小高度（与单行正文最小高度齐平，不撑高单行输入胶囊）
        public static let composerInlinePillMinHeight: CGFloat = pt(18)
        /// 内联微胶囊左右外留白（输入框与已发送气泡共用）：标签与相邻文字之间不再存空格，间距全由它提供，
        /// 取 2pt 让标签贴近文字，又不与相邻字形粘连
        public static let composerInlinePillOuterGap: CGFloat = Spacing.xxs
        /// 输入框内联微胶囊左右内边距
        public static let composerInlinePillHorizontalPadding: CGFloat = pt(7)
        /// 输入框内联微胶囊图标与标题间距
        public static let composerInlinePillIconGap: CGFloat = Spacing.xs
        /// 输入框内联微胶囊标题最大绘制宽度（Mac 略收窄至 168pt；iOS 按 375pt 窄屏输入区可用宽度封顶约 153pt，
        /// 扣除胶囊装饰与光标余量后长文件名不会顶到右侧发送按钮，同时仍容纳常规 8~10 字文件名）
        #if os(iOS)
        public static let composerInlinePillMaxTitleWidth: CGFloat = pt(124)
        #else
        public static let composerInlinePillMaxTitleWidth: CGFloat = pt(168)
        #endif
        /// 未读数字徽标高度（用于 iOS 列表右侧、Mac 头像角标外扩与回到底部浮层）
        public static let unreadBadgeHeight: CGFloat = pt(16)
        /// 未读数字徽标多位数时的水平内边距
        public static let unreadBadgeHorizontalPadding: CGFloat = Spacing.xs
        /// 未读数字徽标字号
        public static let unreadBadgeFontSize: CGFloat = pt(10.5)
        /// 「回到底部」按钮外侧未读徽标向右上探出的偏移量
        public static let jumpUnreadBadgeOffset: CGFloat = pt(5)
        /// 授权 / 提问浮动面板：标题图标容器、内容区与整体最大高度（超出滚动，避免遮挡对话）
        public static let interactionIconSize: CGFloat = pt(28)
        public static let interactionDetailMaxHeight: CGFloat = pt(160)
        public static let interactionPanelMaxHeight: CGFloat = pt(380)
        /// 弹窗标题栏内边距
        public static let sheetHeaderHorizontalPadding: CGFloat = Spacing.xxl
        public static let sheetHeaderVerticalPadding: CGFloat = Spacing.xl
    }

    /// 主动推送 / 定时任务回复的 Callout 样式规范
    public enum Proactive {
        /// 左侧品牌色竖条宽度
        public static let barWidth: CGFloat = pt(2.5)
        /// 左侧竖条首尾端帽圆角半径
        public static let barCornerRadius: CGFloat = barWidth / 2
        /// 左侧竖条填充不透明度（跨平台转 NSColor / UIColor 需固定 Color 常量，无法用分级样式）
        private static let barOpacity: Double = 0.40
        /// 左侧竖条填充色（克制的半透明品牌色）
        public static let barColor: Color = BrandTheme.accent.opacity(barOpacity)
        /// 主动推送内容相对左缘的缩进（含竖条宽度与间距）
        public static let contentIndent: CGFloat = Spacing.xl
        /// 顶部来源标签图标不透明度（略柔和，避免喧宾夺主）
        public static let headerIconOpacity: Double = 0.85
        /// 顶部来源标签胶囊水平内边距
        public static let badgeHorizontalPadding: CGFloat = Spacing.md
        /// 顶部来源标签胶囊垂直内边距
        public static let badgeVerticalPadding: CGFloat = pt(2.5)
    }

    /// 内联标签的三大克制暖色语义层级（告别彩虹色与冷铁灰，全端输入框 / 详情浮层 / @ 菜单 / + 菜单统一同源）
    public enum InlineTokenTone: Equatable, Sendable {
        /// 协作对象（`@Bot`）：品牌暖焦糖色，突出协作主体
        case mention
        /// 能力与技能（工具、技能、系统能力）：低饱和暖陶土色，与品牌焦糖同属暖色系且色相微区分
        case capability
        /// 附件与上下文（文件、媒体、链接、截图、选区、引用）：温润暖石/暖米灰，保持中性克制且带柔和暖意
        case context
    }

    /// 跨平台 RGBA 色值（仅在 `DesignTokens.swift` 内统一维护浅/深双主题微调）
    public struct InlineTokenRGBA: Equatable, Sendable {
        public let red: CGFloat
        public let green: CGFloat
        public let blue: CGFloat
        public let alpha: CGFloat

        public init(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat, _ alpha: CGFloat = 1) {
            self.red = red
            self.green = green
            self.blue = blue
            self.alpha = alpha
        }
    }

    /// 内联微胶囊的明暗双主题色板定义（前景、图标、浅底、极细描边）
    public struct InlineTokenToneSpec: Equatable, Sendable {
        /// 浅色模式下的标题前景色
        public let lightText: InlineTokenRGBA
        /// 浅色模式下的图标前景色
        public let lightIcon: InlineTokenRGBA
        /// 浅色模式下的胶囊浅底色
        public let lightBackground: InlineTokenRGBA
        /// 浅色模式下的胶囊细描边色
        public let lightBorder: InlineTokenRGBA
        /// 深色模式下的标题前景色
        public let darkText: InlineTokenRGBA
        /// 深色模式下的图标前景色
        public let darkIcon: InlineTokenRGBA
        /// 深色模式下的胶囊暗底提亮色
        public let darkBackground: InlineTokenRGBA
        /// 深色模式下的胶囊克制描边色
        public let darkBorder: InlineTokenRGBA
    }

    /// 跨 SwiftUI、AppKit 与 UIKit 的统一语义色映射（消除输入框、详情浮层、@ 菜单多处重复定义）
    public enum SemanticColor {
        /// 输入框内联微胶囊统一中性贴玻璃明暗双主题色板（不再按类型着彩色，靠各标签 SF Symbol 图标区分类型）
        public static let composerPillSpec = InlineTokenToneSpec(
            lightText: InlineTokenRGBA(0.12, 0.12, 0.12, 1),
            lightIcon: InlineTokenRGBA(0.45, 0.45, 0.45, 1),
            lightBackground: InlineTokenRGBA(0, 0, 0, 0.065),
            lightBorder: InlineTokenRGBA(0, 0, 0, 0.11),
            darkText: InlineTokenRGBA(0.94, 0.94, 0.94, 1),
            darkIcon: InlineTokenRGBA(0.75, 0.75, 0.75, 1),
            darkBackground: InlineTokenRGBA(1, 1, 1, 0.12),
            darkBorder: InlineTokenRGBA(1, 1, 1, 0.17)
        )

        /// 协作对象（`@Bot`）明暗双主题色板：浅色稳重深焦糖，深色温润暖杏金
        public static let mentionSpec = InlineTokenToneSpec(
            lightText: InlineTokenRGBA(0.55, 0.32, 0.12, 1),
            lightIcon: InlineTokenRGBA(0.62, 0.37, 0.16, 1),
            lightBackground: InlineTokenRGBA(0.69, 0.42, 0.19, 0.11),
            lightBorder: InlineTokenRGBA(0.69, 0.42, 0.19, 0.24),
            darkText: InlineTokenRGBA(0.87, 0.62, 0.39, 1),
            darkIcon: InlineTokenRGBA(0.87, 0.62, 0.39, 1),
            darkBackground: InlineTokenRGBA(0.85, 0.58, 0.35, 0.18),
            darkBorder: InlineTokenRGBA(0.85, 0.58, 0.35, 0.32)
        )

        /// 能力与技能（工具 / 技能 / 系统能力）明暗双主题色板：低饱和暖陶土 / 暖赤陶
        public static let capabilitySpec = InlineTokenToneSpec(
            lightText: InlineTokenRGBA(0.50, 0.28, 0.23, 1),
            lightIcon: InlineTokenRGBA(0.59, 0.34, 0.29, 1),
            lightBackground: InlineTokenRGBA(0.60, 0.34, 0.28, 0.10),
            lightBorder: InlineTokenRGBA(0.60, 0.34, 0.28, 0.22),
            darkText: InlineTokenRGBA(0.85, 0.58, 0.52, 1),
            darkIcon: InlineTokenRGBA(0.78, 0.50, 0.44, 1),
            darkBackground: InlineTokenRGBA(0.82, 0.54, 0.48, 0.16),
            darkBorder: InlineTokenRGBA(0.82, 0.54, 0.48, 0.28)
        )

        /// 附件与上下文（文件 / 媒体 / 链接 / 截图 / 选区 / 引用）明暗双主题色板：温润暖石 / 暖米灰
        public static let contextSpec = InlineTokenToneSpec(
            lightText: InlineTokenRGBA(0.27, 0.23, 0.20, 1),
            lightIcon: InlineTokenRGBA(0.49, 0.44, 0.39, 1),
            lightBackground: InlineTokenRGBA(0.46, 0.39, 0.33, 0.09),
            lightBorder: InlineTokenRGBA(0.46, 0.39, 0.33, 0.18),
            darkText: InlineTokenRGBA(0.90, 0.87, 0.84, 1),
            darkIcon: InlineTokenRGBA(0.64, 0.59, 0.54, 1),
            darkBackground: InlineTokenRGBA(0.88, 0.81, 0.74, 0.13),
            darkBorder: InlineTokenRGBA(0.88, 0.81, 0.74, 0.22)
        )

        /// 将 16 种 `InlineToken.Kind` 映射为 3 个克制语义层级
        public static func tone(for kind: InlineToken.Kind) -> InlineTokenTone {
            switch kind {
            case .bot:
                return .mention
            case .reminders, .calendar, .notes, .shortcuts, .memory, .tool, .skill:
                return .capability
            case .file, .image, .video, .audio, .url, .screenshot, .selection, .quote:
                return .context
            }
        }

        /// 将 `@` 菜单项映射为对应语义层级
        public static func tone(for item: MentionItem) -> InlineTokenTone {
            switch item.category {
            case .bot:
                return .mention
            case .tool, .skill:
                return .capability
            }
        }

        /// 获取指定语义层级的明暗双主题色板定义
        public static func spec(for tone: InlineTokenTone) -> InlineTokenToneSpec {
            switch tone {
            case .mention: return mentionSpec
            case .capability: return capabilitySpec
            case .context: return contextSpec
            }
        }

        /// 获取指定 `InlineToken.Kind` 的明暗双主题色板定义
        public static func spec(for kind: InlineToken.Kind) -> InlineTokenToneSpec {
            spec(for: tone(for: kind))
        }

        /// SwiftUI 动态前景色（自动随浅/深色外观切换，用于详情浮层图标与 `@` / `+` 菜单徽标）
        public static func color(for kind: InlineToken.Kind) -> Color {
            color(for: tone(for: kind))
        }

        /// SwiftUI 动态前景色（供 `@` 菜单项使用）
        public static func color(for item: MentionItem) -> Color {
            color(for: tone(for: item))
        }

        /// 按语义层级返回自适应明暗主题的 SwiftUI 前景色
        public static func color(for tone: InlineTokenTone) -> Color {
            let s = spec(for: tone)
            #if canImport(UIKit)
            return Color(uiColor: makeDynamicUIColor(light: s.lightIcon, dark: s.darkIcon))
            #elseif canImport(AppKit)
            return Color(nsColor: makeDynamicNSColor(light: s.lightIcon, dark: s.darkIcon))
            #else
            return Color(red: s.lightIcon.red, green: s.lightIcon.green, blue: s.lightIcon.blue, opacity: s.lightIcon.alpha)
            #endif
        }
    }
}

public extension DS.Surface {
    /// 行内代码底色相对系统四级标签色的减淡比例
    nonisolated static let inlineCodeFillFactor: CGFloat = 0.5
    /// 行内代码底色（系统四级标签色再减半，随明暗外观变化；SwiftUI 与原生 Markdown 渲染同源）
    nonisolated static let inlineCodeFill: Color = {
        #if canImport(AppKit)
        Color(nsColor: inlineCodeFillNSColor)
        #else
        Color(uiColor: inlineCodeFillUIColor)
        #endif
    }()
}

#if canImport(AppKit)
public extension DS.Surface {
    /// 行内代码底色的 AppKit 取值
    nonisolated static var inlineCodeFillNSColor: NSColor {
        NSColor(name: nil) { appearance in
            var base = NSColor.quaternaryLabelColor
            appearance.performAsCurrentDrawingAppearance { base = NSColor.quaternaryLabelColor.usingColorSpace(.sRGB) ?? base }
            return base.withAlphaComponent(base.alphaComponent * inlineCodeFillFactor)
        }
    }

    /// 全局页面底色的 AppKit 取值：浅色 sRGB #FFFFFF，深色回退原生 windowBackgroundColor
    static var pageBackgroundNSColor: NSColor {
        NSColor(name: nil) { appearance in
            if appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua {
                var resolved = NSColor.windowBackgroundColor
                appearance.performAsCurrentDrawingAppearance {
                    resolved = NSColor.windowBackgroundColor.usingColorSpace(.sRGB) ?? NSColor.windowBackgroundColor
                }
                return resolved
            }
            let c = DS.Surface.pageBackgroundLight
            return NSColor(srgbRed: c.red, green: c.green, blue: c.blue, alpha: c.alpha)
        }
    }
}

public extension DS.SemanticColor {
    nonisolated fileprivate static func makeDynamicNSColor(light: DS.InlineTokenRGBA, dark: DS.InlineTokenRGBA) -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let c = isDark ? dark : light
            return NSColor(srgbRed: c.red, green: c.green, blue: c.blue, alpha: c.alpha)
        }
    }
}
#endif

#if canImport(UIKit)
public extension BrandTheme {
    /// 系统 `.quaternary` 分级强调色解析出的不透明度（与 SwiftUI `accent.quaternary` 实测一致）
    private static let subtleTintFillAlpha: CGFloat = 0.18
    /// 品牌主色的 UIKit 取值（与 `BrandTheme.accent` 同源，供 UITextView 光标与内联微胶囊绘制使用）
    static var uiAccent: UIColor { UIColor(red: BrandPalette.accentRed, green: BrandPalette.accentGreen, blue: BrandPalette.accentBlue, alpha: 1) }
    /// 浅品牌色底的 UIKit 取值（与 SwiftUI `subtleTintFill` 的 `.quaternary` 分级同义，供 UIKit 层绘制高亮使用）
    static var subtleTintFillUIColor: UIColor { uiAccent.withAlphaComponent(subtleTintFillAlpha) }
}

public extension DS.Surface {
    /// 行内代码底色的 UIKit 取值
    nonisolated static var inlineCodeFillUIColor: UIColor {
        UIColor { traits in
            let base = UIColor.quaternaryLabel.resolvedColor(with: traits)
            return base.withAlphaComponent(base.cgColor.alpha * inlineCodeFillFactor)
        }
    }

    /// 全局页面底色的 UIKit 取值：浅色 sRGB #FFFFFF，深色回退原生 systemBackground
    static var pageBackgroundUIColor: UIColor {
        UIColor { traits in
            if traits.userInterfaceStyle == .dark {
                return UIColor.systemBackground.resolvedColor(with: traits)
            }
            let c = DS.Surface.pageBackgroundLight
            return UIColor(red: c.red, green: c.green, blue: c.blue, alpha: c.alpha)
        }
    }

    /// 原生分组列表卡片底色的 UIKit 取值（与 `DS.Surface.groupedCardBackground` 同源：浅色纯白、深色 #1C1C1E）
    static var groupedCardBackgroundUIColor: UIColor {
        DS.SemanticColor.makeDynamicUIColor(light: DS.Surface.groupedCardLight, dark: DS.Surface.groupedCardDark)
    }

    /// 原生分组列表卡片按压态的 UIKit 取值（浅色极轻柔灰、深色轻微抬亮，替代系统过重的默认选中灰底）
    static var groupedCardPressedBackgroundUIColor: UIColor {
        DS.SemanticColor.makeDynamicUIColor(light: DS.Surface.groupedCardPressedLight, dark: DS.Surface.groupedCardPressedDark)
    }
}

public extension DS.Stroke {
    /// 浅细描边的 UIKit 取值（与 `DS.Stroke.subtleBorder` 同源，自适应明暗外观）
    static var subtleBorderUIColor: UIColor {
        UIColor.label.withAlphaComponent(DS.Stroke.subtleBorderOpacity)
    }
}

public extension DS.SemanticColor {
    fileprivate static func makeDynamicUIColor(light: DS.InlineTokenRGBA, dark: DS.InlineTokenRGBA) -> UIColor {
        UIColor { traits in
            let c = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: c.red, green: c.green, blue: c.blue, alpha: c.alpha)
        }
    }
}
#endif
