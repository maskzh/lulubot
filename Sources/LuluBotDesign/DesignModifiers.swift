import LuluBotCore
import SwiftUI

// MARK: - 共享视觉组件与修饰

/// 原生 SF Pro 键帽胶囊（快捷键一览等位置复用）
public struct ShortcutKeycap: View {
    let text: String

    public init(text: String) {
        self.text = text
    }

    public var body: some View {
        Text(text)
            .font(DS.Typography.shortcut)
            .tracking(DS.Typography.shortcutTracking)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, DS.Spacing.sm)
            .padding(.vertical, DS.Spacing.xxs)
            .background(DS.Surface.infoBadgeFill, in: RoundedRectangle(cornerRadius: DS.Radius.xs, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: DS.Radius.xs, style: .continuous)
                    .strokeBorder(DS.Stroke.subtleBorder, lineWidth: DS.Stroke.thin)
            }
    }
}

extension View {
    /// 信息微胶囊外壳（模型标签、定时任务数、话题数共用）：统一语义字号、内边距与胶囊底，同排并列时等高同灰
    public func infoChip(fill: AnyShapeStyle = DS.Surface.infoBadgeFill) -> some View {
        self
            .font(.caption.weight(.medium))
            .padding(.horizontal, DS.Control.infoChipHorizontalPadding)
            .padding(.vertical, DS.Control.infoChipVerticalPadding)
            .background(fill, in: Capsule())
    }

    /// 统一浮动菜单项行背景与热区（同心 10pt 圆角 + 中性浅灰高亮）
    public func popoverRowSurface(isSelected: Bool) -> some View {
        let fill: AnyShapeStyle = isSelected ? DS.Surface.menuHighlightFill : AnyShapeStyle(.clear)
        let shape = RoundedRectangle(cornerRadius: DS.Popover.rowCornerRadius, style: .continuous)
        return self
            .padding(.horizontal, DS.Popover.rowHorizontalPadding)
            .padding(.vertical, DS.Popover.rowVerticalPadding)
            .background(fill, in: shape)
            .contentShape(shape)
    }

    /// 统一细描边圆角卡片表面（卡片、媒体容器、快捷键分组等复用）
    public func hairlineBorder(
        cornerRadius: CGFloat,
        color: Color = DS.Stroke.subtleBorder,
        lineWidth: CGFloat = DS.Stroke.hairline
    ) -> some View {
        self.overlay {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(color, lineWidth: lineWidth)
        }
    }

    /// 固定行数的列表预览排版：无论空串、单行还是多行（含中英文混排与行距）均保持严格等高
    public func fixedPreviewLines(
        _ lines: Int,
        font: Font = .subheadline,
        lineSpacing: CGFloat = DS.Spacing.xxs
    ) -> some View {
        modifier(FixedPreviewLinesModifier(lines: lines, font: font, lineSpacing: lineSpacing))
    }
}

/// 固定多行列表预览修饰符：用隐藏的多行中英混合模板撑起恒定高度，再在顶对齐浮层中绘制真实文本。
/// 绕过 SwiftUI `.lineLimit(n, reservesSpace: true)` 在空串、单行与多行（含 `.lineSpacing`）之间的高度漂移。
private struct FixedPreviewLinesModifier: ViewModifier {
    let lines: Int
    let font: Font
    let lineSpacing: CGFloat

    /// 单行基准占位样本（同时含拉丁升降部与中文，覆盖混排最大行高）
    private static let sampleLine = "Ag中"

    private var placeholderText: String {
        Array(repeating: Self.sampleLine, count: max(1, lines)).joined(separator: "\n")
    }

    func body(content: Content) -> some View {
        Text(placeholderText)
            .hidden()
            .accessibilityHidden(true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .topLeading) {
                content
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(font)
            .lineSpacing(lineSpacing)
            .lineLimit(lines)
    }
}

// MARK: - 统一悬停反馈（以侧边栏底部「快捷键 / 应用设置」按钮为准）

/// 悬停反馈：悬停时铺中性浅灰底，可选把前景由 secondary 提亮为 primary（标签内显式指定的前景色优先）
struct HoverHighlightModifier: ViewModifier {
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

    /// 高亮判定：悬停、允许高亮且控件可用时才显示底色
    static func isHighlighted(isHovering: Bool, isActive: Bool, isEnabled: Bool) -> Bool {
        isHovering && isActive && isEnabled
    }

    func body(content: Content) -> some View {
        let isHighlighted = Self.isHighlighted(isHovering: isHovering, isActive: isActive, isEnabled: isEnabled)
        content
            .modifier(BrightenedForeground(isEnabled: brightensForeground, isHighlighted: isHighlighted))
            .background {
                // 底色常驻、只动画不透明度，避免滚动扫过行时反复插入 / 删除背景视图
                if let shape {
                    shape.fill(fill)
                        .opacity(isHighlighted ? 1 : 0)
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
    /// 对话正文的文字选择：Mac 与 iOS 均支持直接选择文本复制
    public func chatTextSelection() -> some View {
        textSelection(.enabled)
    }

    /// 图标按钮（工具按钮、卡片操作、侧栏底部按钮）：悬停即时铺圆形中性灰底 + 前景提亮（同系统）；标签需有固定方形热区
    public func hoverIconButton() -> some View {
        modifier(HoverHighlightModifier(
            shape: AnyShape(Circle()), brightensForeground: true, isActive: true,
            fill: DS.Surface.iconHoverFill, animated: false
        ))
    }

    /// 文字按钮、折叠开关、无固定热区的行内小图标：悬停只把前景由 secondary 提亮为 primary
    public func hoverTextButton() -> some View {
        modifier(HoverHighlightModifier(shape: nil, brightensForeground: true, isActive: true))
    }

    /// 可点击整行、胶囊、标签、头像（含侧栏行）：悬停按给定形状铺中性浅灰底，不改前景；已选中时不叠加悬停底
    public func hoverRow(in shape: some Shape, isSelected: Bool = false) -> some View {
        modifier(HoverHighlightModifier(shape: AnyShape(shape), brightensForeground: false, isActive: !isSelected))
    }

    /// 内容内主操作按钮：实心品牌色主按钮（全仓库唯一允许使用 `.borderedProminent` 的入口）
    public func brandProminentButtonStyle() -> some View {
        buttonStyle(.borderedProminent).tint(BrandTheme.accent)
    }

    /// 中性次要按钮（拒绝、退出登录等）：系统 bordered 灰底，不用品牌色（标签文字请显式用 `.primary`）
    public func neutralBorderedButtonStyle() -> some View {
        buttonStyle(.bordered).tint(.gray)
    }
}

extension EnvironmentValues {
    /// 对话内容区字号（仅作用于消息正文、Markdown 标题/列表/代码块/表格）
    @Entry public var chatFontSize: ChatFontSize = .medium
}
