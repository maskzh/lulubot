import LuluBotCore
import AppKit
import SwiftUI

// MARK: - 品牌主题

/// 全局品牌色定义（克制的深青色）：仅用于主要 CTA、选中指示、品牌徽标、光标与用户消息轻底色，不污染中性玻璃控件
enum BrandTheme {
    /// 品牌主色：鹿皮焦糖色（与应用图标底色同源，白字按钮上保持可读对比度）
    /// 与 AppBundle/Assets.xcassets 的 AccentColor（App 强调色，系统焦点环等用它）取值一致，改动时两处同步
    static let accent = Color(red: 0.69, green: 0.42, blue: 0.19)
    nonisolated static var nsAccent: NSColor { NSColor(srgbRed: 0.69, green: 0.42, blue: 0.19, alpha: 1) }

    /// 品牌色实心底上的前景色（用户气泡文字、首字头像文字）
    static let onAccent: Color = .white
    /// 用户消息气泡：实心品牌色
    static let userBubbleFill = accent
    /// 浅品牌色底：悬停高亮、页签选中、Lead 标签底衬（与系统带色按钮底色一致）。
    /// 用系统分级样式从品牌色派生（与系统带色按钮底色同一算法），随浅色 / 深色外观自动适配
    static let subtleTintFill = AnyShapeStyle(accent.quaternary)
    /// 列表 / 浮动菜单行选中底：按外观取不同系统分级——浅色用 quaternary，
    /// 深色背景本身暗，同样透明度辨识度过低，改用 tertiary
    static let selectionTintFill = AnyShapeStyle(SelectionTintStyle())
    /// 输入框聚焦描边（系统分级样式派生，与系统聚焦环同为半透明强调色）
    static let focusRing = AnyShapeStyle(accent.secondary)
    /// 问卷/强调卡片细描边
    static let cardAccentBorder = accent.opacity(0.40)
}

/// 列表选中底的外观自适应样式（见 BrandTheme.selectionTintFill）
struct SelectionTintStyle: ShapeStyle {
    func resolve(in environment: EnvironmentValues) -> AnyShapeStyle {
        environment.colorScheme == .dark
            ? AnyShapeStyle(BrandTheme.accent.tertiary)
            : AnyShapeStyle(BrandTheme.accent.quaternary)
    }
}

// MARK: - 窗口与浮层布局规范

/// 全应用统一的窗口尺寸与浮层边距规范（主窗口、Bot 独立窗口、设置窗口共用，杜绝边距不一致）
enum WindowLayout {
    /// 顶部浮动栏（Bot 胶囊 / 设置分页 / 右上角按钮）与底部输入框共用的垂直外边距
    static let edgeVerticalInset: CGFloat = 14
    /// 顶部右侧按钮与底部输入框共用的水平外边距
    static let edgeHorizontalInset: CGFloat = 16
    /// 顶部玻璃胶囊与底部输入框单行高度（严格等高）
    static let controlHeight: CGFloat = 36
    /// 顶部柔和渐隐遮罩高度（edgeVerticalInset + controlHeight + 渐隐余量）
    static let topFadeHeight: CGFloat = edgeVerticalInset + controlHeight + 18
    /// 浮动菜单相对触发按钮的间距（+ 菜单、@ 菜单、⌘K 更多菜单统一）
    static let popoverSpacing: CGFloat = 8
    /// 顶部「更多」菜单距顶边偏移（edgeVerticalInset + controlHeight + popoverSpacing）
    static let topMenuOffset: CGFloat = edgeVerticalInset + controlHeight + popoverSpacing
    /// 对话阅读区与输入框统一的最大宽度
    static let maxContentWidth: CGFloat = 720
    /// macOS List 自带的行左右边距（listRowInsets 清零后仍保留）
    static let listRowHorizontalInset: CGFloat = 8
    /// 聊天记录内容区水平内边距：加上 List 自带边距后与输入框外缘相同，消息左右边缘对齐输入框
    static let transcriptHorizontalPadding: CGFloat = edgeHorizontalInset - listRowHorizontalInset
    /// 左侧常驻头像栏宽度（macOS 27 unified 红绿灯左缘 20pt、宽 59pt，20 + 59 + 20 = 99pt 严格左右对称）
    static let railWidth: CGFloat = 99
    /// 左侧常驻头像直径（含 4pt 选中圈外径 58pt，左右各留 20.5pt 与红绿灯边距对齐）
    static let railAvatarSize: CGFloat = 50

    /// 主窗口默认与最小尺寸
    static let mainDefaultSize = NSSize(width: 720, height: 600)
    static let mainMinSize = NSSize(width: 520, height: 420)
    /// Bot 独立窗口默认与最小尺寸
    static let standaloneDefaultSize = NSSize(width: 620, height: 560)
    static let standaloneMinSize = NSSize(width: 440, height: 400)
    /// 设置窗口默认与最小尺寸
    static let settingsDefaultSize = NSSize(width: 580, height: 580)
    static let settingsMinSize = NSSize(width: 520, height: 480)
}

// MARK: - 统一设计系统 Token（对齐 macOS 27 Liquid Glass & 同心圆角规范）

enum DS {
    /// 连续圆角阶梯（所有圆角均使用 `.continuous` 曲率，满足外圆角 = 内圆角 + 内边距的同心关系）
    enum Radius {
        /// 键帽、微标签
        static let xs: CGFloat = 6
        /// 代码块、表格、快捷键槽位、问卷选项行
        static let sm: CGFloat = 8
        /// 浮动菜单项行（与 popover 16pt - padding 6pt = 10pt 严格同心）
        static let md: CGFloat = 10
        /// 卡片、紧凑图片、快捷键分组、拖拽高亮框
        static let lg: CGFloat = 12
        /// 单图 / 视频卡片
        static let xl: CGFloat = 14
        /// 所有 Liquid Glass 浮动菜单外框（+ / @ / ⌘K）
        static let popover: CGFloat = 16
        /// 覆盖输入框的授权 / 提问浮动面板（16pt 内边距 + 内部 4pt 圆角元素保持视觉同心）
        static let panel: CGFloat = 20
        /// 用户对话气泡（与单行 36pt 输入框胶囊严格同曲率 18pt）
        static let bubble: CGFloat = WindowLayout.controlHeight / 2
    }

    /// 统一间距阶梯（4pt 主基准，辅以微调 2pt / 6pt / 10pt）
    enum Spacing {
        static let xxs: CGFloat = 2
        static let xs: CGFloat = 4
        static let sm: CGFloat = 6
        static let md: CGFloat = 8
        static let lg: CGFloat = 10
        static let xl: CGFloat = 12
        static let xxl: CGFloat = 16
        static let section: CGFloat = 20
    }

    /// 细描边与焦点环规范
    enum Stroke {
        static let thin: CGFloat = 0.5
        static let hairline: CGFloat = 0.75
        static let focus: CGFloat = 1.5
        static let selectionRing: CGFloat = 2
        static let dropRing: CGFloat = 3

        static let subtleBorder: Color = .primary.opacity(0.10)
        static let controlBorder: Color = .primary.opacity(0.12)
        static let hoverBorder: Color = .primary.opacity(0.22)
    }

    /// 表面高亮底色（遵循 macOS 27 Liquid Glass 轻半透明中性选态）
    enum Surface {
        /// 浮动菜单行高亮（新建 Bot、⌘K、+、@）：中性浅灰，删除行也一样
        static let menuHighlightFill = AnyShapeStyle(.fill.tertiary)
        static let tabPillFill = BrandTheme.subtleTintFill
        /// 可点击元素悬停浅底（整行、胶囊、标签、头像）
        static let hoverFill = BrandTheme.subtleTintFill
        /// 图标按钮悬停浅底：中性灰，同系统图标按钮
        static let iconHoverFill = AnyShapeStyle(.fill.tertiary)
    }

    /// 标准动效曲线（搭配 `resolve(_:reduceMotion:)` 完整尊重系统「减弱动态效果」）
    enum Motion {
        static let quick: Animation = .snappy(duration: 0.18)
        static let standard: Animation = .snappy(duration: 0.22)
        static let popover: Animation = .spring(response: 0.28, dampingFraction: 0.8)
        static let morph: Animation = .spring(response: 0.32, dampingFraction: 0.68)
        /// 悬停反馈的短淡入淡出
        static let hover: Animation = .easeOut(duration: 0.12)

        static func resolve(_ animation: Animation, reduceMotion: Bool) -> Animation {
            reduceMotion ? .easeInOut(duration: 0.15) : animation
        }
    }

    /// 排版辅助规范（一律基于系统语义字号，自动响应 macOS 字体大小设置）
    enum Typography {
        /// 快捷键键帽与菜单快捷键统一使用 SF Pro 等宽数字（避免 SF Mono 拉伸符号）
        static let shortcut: Font = .system(.subheadline, design: .default, weight: .medium).monospacedDigit()
        static let shortcutTracking: CGFloat = 0.35
        static let sectionHeader: Font = .subheadline.weight(.semibold)
    }

    /// 所有浮动菜单（`+`、`@`、`⌘K`、侧栏新建 Bot）共享的同心几何规范
    enum Popover {
        static let cornerRadius: CGFloat = Radius.popover
        /// 外圆角 16pt - 内边距 6pt = 内圆角 10pt，数学严格同心
        static let containerPadding: CGFloat = Spacing.sm
        static let rowCornerRadius: CGFloat = Radius.md
        static let rowHorizontalPadding: CGFloat = Spacing.md
        static let rowVerticalPadding: CGFloat = Spacing.sm
        static let iconSize: CGFloat = 28
        static let iconTextSpacing: CGFloat = Spacing.lg
    }

    /// 标准控件尺寸规范
    enum Control {
        /// 行内小图标按钮（Bot 详情浮层、子 Agent 行、文件行等）的统一圆形热区直径
        static let smallIconButtonSize: CGFloat = 22
        /// 快捷键录制槽位尺寸
        static let hotKeyMinWidth: CGFloat = 112
        static let hotKeyMaxWidth: CGFloat = 132
        static let hotKeyHeight: CGFloat = 26
        /// Bot 信息浮层单行可编辑项（Agent、全局快捷键）的最小行高：取编辑态最高控件（快捷键槽位），切换编辑态不抖动
        static let editableRowMinHeight: CGFloat = hotKeyHeight
        /// 输入框内发送/停止圆形按钮（26pt 置入 36pt 胶囊：上/下/右均为 5pt，13 + 5 = 18 严格同心）
        static let composerButtonSize: CGFloat = 26
        static let composerButtonInset: CGFloat = (WindowLayout.controlHeight - composerButtonSize) / 2
        /// 顶部设置分页胶囊内单个标签尺寸（28pt 置入 36pt 胶囊：上/下/左右均为 4pt，14 + 4 = 18 严格同心）
        static let tabItemWidth: CGFloat = 40
        static let tabItemHeight: CGFloat = 28
        static let tabBarHorizontalPadding: CGFloat = (WindowLayout.controlHeight - tabItemHeight) / 2
        /// 「回到底部」圆形玻璃按钮直径（比 36pt 输入区按钮小一号，视觉轻盈不抢焦点）
        static let jumpToBottomSize: CGFloat = 28
        /// 授权 / 提问浮动面板：标题图标容器、内容区与整体最大高度（超出滚动，避免遮挡对话）
        static let interactionIconSize: CGFloat = 28
        static let interactionDetailMaxHeight: CGFloat = 160
        static let interactionPanelMaxHeight: CGFloat = 380
        /// 弹窗标题栏内边距
        static let sheetHeaderHorizontalPadding: CGFloat = Spacing.xxl
        static let sheetHeaderVerticalPadding: CGFloat = Spacing.xl
    }

    /// 主动推送 / 定时任务回复的 Callout 样式规范
    enum Proactive {
        /// 左侧品牌色竖条宽度
        static let barWidth: CGFloat = 2.5
        /// 左侧竖条首尾端帽圆角半径
        static let barCornerRadius: CGFloat = barWidth / 2
        /// 左侧竖条填充色（克制的半透明品牌色）
        static let barColor: Color = BrandTheme.accent.opacity(0.40)
        /// 主动推送内容相对左缘的缩进（含竖条宽度与间距）
        static let contentIndent: CGFloat = Spacing.xl
        /// 顶部来源标签图标不透明度（略柔和，避免喧宾夺主）
        static let headerIconOpacity: Double = 0.85
        /// 顶部来源标签胶囊水平内边距
        static let badgeHorizontalPadding: CGFloat = Spacing.md
        /// 顶部来源标签胶囊垂直内边距
        static let badgeVerticalPadding: CGFloat = 2.5
    }

    /// 跨 SwiftUI 与 AppKit 的统一语义色映射（消除输入框、已发送气泡、@ 菜单三处重复定义）
    enum SemanticColor {
        static func color(for kind: InlineToken.Kind) -> Color {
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

        nonisolated static func nsColor(for kind: InlineToken.Kind) -> NSColor {
            switch kind {
            case .screenshot, .shortcuts: return .systemIndigo
            case .image, .file, .url, .reminders: return .systemBlue
            case .video: return .systemPink
            case .audio, .selection, .notes: return .systemOrange
            case .calendar: return .systemRed
            case .memory: return .systemPurple
            case .tool, .skill, .bot, .quote: return BrandTheme.nsAccent
            }
        }

        static func color(for item: MentionItem) -> Color {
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

// MARK: - 共享原生视觉组件

/// 顶部柔和渐隐遮罩（设置窗口用；聊天窗口改用系统滚动边缘效果。保证滚动内容在顶部玻璃胶囊下方自然隐去）
struct TopEdgeFadeOverlay: View {
    var body: some View {
        LinearGradient(
            stops: [
                .init(color: Color(nsColor: .windowBackgroundColor).opacity(0.96), location: 0),
                .init(color: Color(nsColor: .windowBackgroundColor).opacity(0.75), location: 0.55),
                .init(color: Color(nsColor: .windowBackgroundColor).opacity(0), location: 1)
            ],
            startPoint: .top,
            endPoint: .bottom
        )
        .frame(height: WindowLayout.topFadeHeight)
        .ignoresSafeArea(edges: .top)
        .allowsHitTesting(false)
    }
}

/// 统一弹窗标题栏（快捷键一览等所有 Sheet 共用）
struct SheetHeader<Trailing: View>: View {
    let title: String
    let onClose: () -> Void
    @ViewBuilder let trailing: Trailing

    init(title: String, onClose: @escaping () -> Void, @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.onClose = onClose
        self.trailing = trailing()
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: DS.Spacing.lg) {
                Text(title)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                trailing
                Button(action: onClose) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .symbolRenderingMode(.hierarchical)
                }
                .buttonStyle(.plain)
                .hoverTextButton()
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel(L("关闭", "Close"))
                .help(L("关闭 (Esc)", "Close (Esc)"))
            }
            .padding(.horizontal, DS.Control.sheetHeaderHorizontalPadding)
            .padding(.vertical, DS.Control.sheetHeaderVerticalPadding)

            Divider()
        }
    }
}

extension SheetHeader where Trailing == EmptyView {
    init(title: String, onClose: @escaping () -> Void) {
        self.init(title: title, onClose: onClose) { EmptyView() }
    }
}

/// 原生 SF Pro 键帽胶囊（快捷键一览等位置复用）
struct ShortcutKeycap: View {
    let text: String

    var body: some View {
        Text(text)
            .font(DS.Typography.shortcut)
            .tracking(DS.Typography.shortcutTracking)
            .foregroundStyle(.primary.opacity(0.82))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(.fill.tertiary, in: RoundedRectangle(cornerRadius: DS.Radius.xs, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: DS.Radius.xs, style: .continuous)
                    .strokeBorder(.primary.opacity(0.08), lineWidth: DS.Stroke.thin)
            }
    }
}

extension View {
    /// 统一浮动菜单项行背景与热区（同心 10pt 圆角 + 中性浅灰高亮）
    func popoverRowSurface(isSelected: Bool) -> some View {
        let fill: AnyShapeStyle = isSelected ? DS.Surface.menuHighlightFill : AnyShapeStyle(.clear)
        let shape = RoundedRectangle(cornerRadius: DS.Popover.rowCornerRadius, style: .continuous)
        return self
            .padding(.horizontal, DS.Popover.rowHorizontalPadding)
            .padding(.vertical, DS.Popover.rowVerticalPadding)
            .background(fill, in: shape)
            .contentShape(shape)
    }

    /// 统一细描边圆角卡片表面（卡片、媒体容器、快捷键分组等复用）
    func hairlineBorder(
        cornerRadius: CGFloat,
        color: Color = DS.Stroke.subtleBorder,
        lineWidth: CGFloat = DS.Stroke.hairline
    ) -> some View {
        self.overlay {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(color, lineWidth: lineWidth)
        }
    }
}

// MARK: - 统一悬停反馈（以侧边栏底部「快捷键 / 应用设置」按钮为准）

/// 悬停反馈：悬停时铺浅品牌色底，可选把前景由 secondary 提亮为 primary（标签内显式指定的前景色优先）
private struct HoverHighlightModifier: ViewModifier {
    /// 悬停底色形状，nil 表示只提亮前景
    let shape: AnyShape?
    let brightensForeground: Bool
    let isActive: Bool
    /// 悬停底色
    var fill: AnyShapeStyle = DS.Surface.hoverFill
    /// 是否淡入淡出（图标按钮同系统即时出现）
    var animated = true

    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovering = false

    func body(content: Content) -> some View {
        let isHighlighted = isHovering && isActive && isEnabled
        content
            .modifier(BrightenedForeground(isEnabled: brightensForeground, isHighlighted: isHighlighted))
            .background {
                if isHighlighted, let shape {
                    shape.fill(fill)
                }
            }
            .onHover { hovering in
                if animated {
                    withAnimation(DS.Motion.hover) { isHovering = hovering }
                } else {
                    isHovering = hovering
                }
            }
    }
}

private struct BrightenedForeground: ViewModifier {
    let isEnabled: Bool
    let isHighlighted: Bool

    func body(content: Content) -> some View {
        if isEnabled {
            content.foregroundStyle(isHighlighted ? .primary : .secondary)
        } else {
            content
        }
    }
}

/// 悬停规范的三个入口，对应 AGENTS.md「交互状态规范」各类元素，新增可点击元素直接套用
extension View {
    /// 图标按钮（工具按钮、卡片操作、侧栏底部按钮）：悬停即时铺圆形中性灰底 + 前景提亮（同系统）；标签需有固定方形热区
    func hoverIconButton() -> some View {
        modifier(HoverHighlightModifier(
            shape: AnyShape(Circle()), brightensForeground: true, isActive: true,
            fill: DS.Surface.iconHoverFill, animated: false
        ))
    }

    /// 文字按钮、折叠开关、无固定热区的行内小图标：悬停只把前景由 secondary 提亮为 primary
    func hoverTextButton() -> some View {
        modifier(HoverHighlightModifier(shape: nil, brightensForeground: true, isActive: true))
    }

    /// 可点击整行、胶囊、标签、头像：悬停按给定形状铺浅底，不改前景；已选中时不叠加悬停底
    func hoverRow(in shape: some Shape, isSelected: Bool = false) -> some View {
        modifier(HoverHighlightModifier(shape: AnyShape(shape), brightensForeground: false, isActive: !isSelected))
    }
}

// MARK: - 统一浮动菜单本地事件监听（消除 4 处重复的 NSEvent 监听与泄漏风险）

/// 浮动菜单打开期间的本地事件监听器：统一处理「点外部自动收起」与「↑↓ / ⌃P ⌃N / ↩ / Esc 列表键盘导航」
@MainActor
final class PopoverEventMonitor {
    private nonisolated(unsafe) var monitor: Any?

    func start(
        isHoveringPopover: @escaping @MainActor () -> Bool,
        onNavigate: @escaping @MainActor (ListNavigationAction) -> Bool,
        onDismiss: @escaping @MainActor () -> Void
    ) {
        stop()
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { event in
            if event.type == .keyDown {
                guard let action = KeyboardShortcutMatcher.listNavigation(for: event) else {
                    return event
                }
                return onNavigate(action) ? nil : event
            }
            if !isHoveringPopover() {
                Task { @MainActor in onDismiss() }
            }
            return event
        }
    }

    func stop() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }

    deinit {
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
    }
}

extension EnvironmentValues {
    /// 对话内容区字号（仅作用于消息正文、Markdown 标题/列表/代码块/表格）
    @Entry var chatFontSize: ChatFontSize = .medium
}
