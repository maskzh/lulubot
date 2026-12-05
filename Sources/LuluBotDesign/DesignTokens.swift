import LuluBotCore
import SwiftUI

// Mac 与 iOS 共用的一套设计规范：品牌色、间距、圆角、描边、动效与语义色（见 AGENTS.md 第 2 节）

// MARK: - 品牌主题

/// 全局品牌色定义（克制的深青色）：仅用于主要 CTA、选中指示、品牌徽标、光标与用户消息轻底色，不污染中性玻璃控件
public enum BrandTheme {
    /// 品牌主色：鹿皮焦糖色（与应用图标底色同源，白字按钮上保持可读对比度）
    /// 与 AppBundle/Assets.xcassets 的 AccentColor（App 强调色，系统焦点环等用它）取值一致，改动时两处同步
    public static let accent = Color(red: 0.69, green: 0.42, blue: 0.19)

    /// 品牌色实心底上的前景色（用户气泡文字、首字头像文字）
    public static let onAccent: Color = .white
    /// 用户消息气泡：实心品牌色
    public static let userBubbleFill = accent
    /// 浅品牌色底：悬停高亮、页签选中、Lead 标签底衬（与系统带色按钮底色一致）。
    /// 用系统分级样式从品牌色派生（与系统带色按钮底色同一算法），随浅色 / 深色外观自动适配
    public static let subtleTintFill = AnyShapeStyle(accent.quaternary)
    /// 列表 / 浮动菜单行选中底：按外观取不同系统分级——浅色用 quaternary，
    /// 深色背景本身暗，同样透明度辨识度过低，改用 tertiary
    public static let selectionTintFill = AnyShapeStyle(SelectionTintStyle())
    /// 输入框聚焦描边（系统分级样式派生，与系统聚焦环同为半透明强调色）
    public static let focusRing = AnyShapeStyle(accent.secondary)
    /// 问卷/强调卡片细描边
    public static let cardAccentBorder = accent.opacity(0.40)
}

/// 列表选中底的外观自适应样式（见 BrandTheme.selectionTintFill）
public struct SelectionTintStyle: ShapeStyle {
    public func resolve(in environment: EnvironmentValues) -> AnyShapeStyle {
        environment.colorScheme == .dark
            ? AnyShapeStyle(BrandTheme.accent.tertiary)
            : AnyShapeStyle(BrandTheme.accent.quaternary)
    }
}

// MARK: - 统一设计系统 Token（对齐 Liquid Glass 与同心圆角规范）

public enum DS {
    /// 平台尺寸倍率：iOS 系统字阶整体是 Mac 的 17/13（正文 13→17pt），iOS 上间距、圆角、控件尺寸同比放大，两端比例一致
    #if os(iOS)
    public static let platformScale: CGFloat = 17.0 / 13.0
    #else
    public static let platformScale: CGFloat = 1
    #endif

    /// 连续圆角阶梯（所有圆角均使用 `.continuous` 曲率，满足外圆角 = 内圆角 + 内边距的同心关系）
    public enum Radius {
        /// 键帽、微标签
        public static let xs: CGFloat = 6 * platformScale
        /// 代码块、表格、快捷键槽位、问卷选项行
        public static let sm: CGFloat = 8 * platformScale
        /// 浮动菜单项行（与 popover 16pt - padding 6pt = 10pt 严格同心）
        public static let md: CGFloat = 10 * platformScale
        /// 卡片、紧凑图片、快捷键分组、拖拽高亮框
        public static let lg: CGFloat = 12 * platformScale
        /// 单图 / 视频卡片
        public static let xl: CGFloat = 14 * platformScale
        /// 所有 Liquid Glass 浮动菜单外框（+ / @ / ⌘K）
        public static let popover: CGFloat = 16 * platformScale
        /// 覆盖输入框的授权 / 提问浮动面板（16pt 内边距 + 内部 4pt 圆角元素保持视觉同心）
        public static let panel: CGFloat = 20 * platformScale
        /// 用户对话气泡（与单行 36pt 输入框胶囊严格同曲率 18pt）
        public static let bubble: CGFloat = Control.capsuleHeight / 2
    }

    /// 统一间距阶梯（4pt 主基准，辅以微调 2pt / 6pt / 10pt）
    public enum Spacing {
        public static let xxs: CGFloat = 2 * platformScale
        public static let xs: CGFloat = 4 * platformScale
        public static let sm: CGFloat = 6 * platformScale
        public static let md: CGFloat = 8 * platformScale
        public static let lg: CGFloat = 10 * platformScale
        public static let xl: CGFloat = 12 * platformScale
        public static let xxl: CGFloat = 16 * platformScale
        public static let section: CGFloat = 20 * platformScale
    }

    /// 细描边与焦点环规范
    public enum Stroke {
        public static let thin: CGFloat = 0.5
        public static let hairline: CGFloat = 0.75
        public static let focus: CGFloat = 1.5
        public static let selectionRing: CGFloat = 2
        public static let dropRing: CGFloat = 3

        public static let subtleBorder: Color = .primary.opacity(0.10)
        public static let controlBorder: Color = .primary.opacity(0.12)
        public static let hoverBorder: Color = .primary.opacity(0.22)
    }

    /// 表面高亮底色（遵循 macOS 27 Liquid Glass 轻半透明中性选态）
    public enum Surface {
        /// 浮动菜单行高亮（新建 Bot、⌘K、+、@）：中性浅灰，删除行也一样
        public static let menuHighlightFill = AnyShapeStyle(.fill.tertiary)
        public static let tabPillFill = BrandTheme.subtleTintFill
        /// 可点击元素悬停浅底（整行、胶囊、标签、头像）
        public static let hoverFill = BrandTheme.subtleTintFill
        /// 图标按钮悬停浅底：中性灰，同系统图标按钮
        public static let iconHoverFill = AnyShapeStyle(.fill.tertiary)
    }

    /// 标准动效曲线（搭配 `resolve(_:reduceMotion:)` 完整尊重系统「减弱动态效果」）
    public enum Motion {
        public static let quick: Animation = .snappy(duration: 0.18)
        public static let standard: Animation = .snappy(duration: 0.22)
        public static let popover: Animation = .spring(response: 0.28, dampingFraction: 0.8)
        public static let morph: Animation = .spring(response: 0.32, dampingFraction: 0.68)
        /// 悬停反馈的短淡入淡出
        public static let hover: Animation = .easeOut(duration: 0.12)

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
    }

    /// 所有浮动菜单（`+`、`@`、`⌘K`、侧栏新建 Bot）共享的同心几何规范
    public enum Popover {
        public static let cornerRadius: CGFloat = Radius.popover
        /// 外圆角 16pt - 内边距 6pt = 内圆角 10pt，数学严格同心
        public static let containerPadding: CGFloat = Spacing.sm
        public static let rowCornerRadius: CGFloat = Radius.md
        public static let rowHorizontalPadding: CGFloat = Spacing.md
        public static let rowVerticalPadding: CGFloat = Spacing.sm
        public static let iconSize: CGFloat = 28 * platformScale
        public static let iconTextSpacing: CGFloat = Spacing.lg
    }

    /// 标准控件尺寸规范
    public enum Control {
        /// 顶部玻璃胶囊与底部输入框单行高度（严格等高）
        public static let capsuleHeight: CGFloat = 36 * platformScale
        /// 行内小图标按钮（Bot 详情浮层、子 Agent 行、文件行等）的统一圆形热区直径
        public static let smallIconButtonSize: CGFloat = 22 * platformScale
        /// 快捷键录制槽位尺寸
        public static let hotKeyMinWidth: CGFloat = 112 * platformScale
        public static let hotKeyMaxWidth: CGFloat = 132 * platformScale
        public static let hotKeyHeight: CGFloat = 26 * platformScale
        /// Bot 信息浮层单行可编辑项（Agent、全局快捷键）的最小行高：取编辑态最高控件（快捷键槽位），切换编辑态不抖动
        public static let editableRowMinHeight: CGFloat = hotKeyHeight
        /// 输入框内发送/停止圆形按钮（26pt 置入 36pt 胶囊：上/下/右均为 5pt，13 + 5 = 18 严格同心）
        public static let composerButtonSize: CGFloat = 26 * platformScale
        public static let composerButtonInset: CGFloat = (Control.capsuleHeight - composerButtonSize) / 2
        /// 顶部设置分页胶囊内单个标签尺寸（28pt 置入 36pt 胶囊：上/下/左右均为 4pt，14 + 4 = 18 严格同心）
        public static let tabItemWidth: CGFloat = 40 * platformScale
        public static let tabItemHeight: CGFloat = 28 * platformScale
        public static let tabBarHorizontalPadding: CGFloat = (Control.capsuleHeight - tabItemHeight) / 2
        /// 「回到底部」圆形玻璃按钮直径（比 36pt 输入区按钮小一号，视觉轻盈不抢焦点）
        public static let jumpToBottomSize: CGFloat = 28 * platformScale
        /// 授权 / 提问浮动面板：标题图标容器、内容区与整体最大高度（超出滚动，避免遮挡对话）
        public static let interactionIconSize: CGFloat = 28 * platformScale
        public static let interactionDetailMaxHeight: CGFloat = 160 * platformScale
        public static let interactionPanelMaxHeight: CGFloat = 380 * platformScale
        /// 弹窗标题栏内边距
        public static let sheetHeaderHorizontalPadding: CGFloat = Spacing.xxl
        public static let sheetHeaderVerticalPadding: CGFloat = Spacing.xl
    }

    /// 主动推送 / 定时任务回复的 Callout 样式规范
    public enum Proactive {
        /// 左侧品牌色竖条宽度
        public static let barWidth: CGFloat = 2.5 * platformScale
        /// 左侧竖条首尾端帽圆角半径
        public static let barCornerRadius: CGFloat = barWidth / 2
        /// 左侧竖条填充色（克制的半透明品牌色）
        public static let barColor: Color = BrandTheme.accent.opacity(0.40)
        /// 主动推送内容相对左缘的缩进（含竖条宽度与间距）
        public static let contentIndent: CGFloat = Spacing.xl
        /// 顶部来源标签图标不透明度（略柔和，避免喧宾夺主）
        public static let headerIconOpacity: Double = 0.85
        /// 顶部来源标签胶囊水平内边距
        public static let badgeHorizontalPadding: CGFloat = Spacing.md
        /// 顶部来源标签胶囊垂直内边距
        public static let badgeVerticalPadding: CGFloat = 2.5 * platformScale
    }

    /// 跨 SwiftUI 与 AppKit 的统一语义色映射（消除输入框、已发送气泡、@ 菜单三处重复定义）
    public enum SemanticColor {
        public static func color(for kind: InlineToken.Kind) -> Color {
            switch kind {
            case .screenshot, .shortcuts: return .indigo
            case .image, .file, .url, .reminders: return .blue
            case .video: return .pink
            case .audio, .selection, .notes: return .orange
            case .calendar: return .red
            case .memory: return .purple
            case .tool, .skill, .bot, .quote: return BrandTheme.accent
            }
        }

        public static func color(for item: MentionItem) -> Color {
            switch item.referenceName.lowercased() {
            case "reminders": return color(for: .reminders)
            case "calendar": return color(for: .calendar)
            case "notes": return color(for: .notes)
            case "shortcuts": return color(for: .shortcuts)
            case "memory": return color(for: .memory)
            default:
                switch item.category {
                case .tool: return color(for: .tool)
                case .skill: return color(for: .skill)
                case .bot: return color(for: .bot)
                }
            }
        }
    }
}
