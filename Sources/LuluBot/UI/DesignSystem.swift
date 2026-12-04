import AppKit
import LuluBotCore
import LuluBotDesign
import SwiftUI

// 平台无关的设计令牌与修饰（BrandTheme、DS、悬停与卡片修饰、头像）在 LuluBotDesign，Mac 与 iOS 共用；这里只放 Mac 专属部分

// MARK: - 品牌主题（AppKit 取值）

extension BrandTheme {
    nonisolated static var nsAccent: NSColor { NSColor(srgbRed: 0.69, green: 0.42, blue: 0.19, alpha: 1) }
}

extension DS.SemanticColor {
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
}

// MARK: - 窗口与浮层布局规范

/// 全应用统一的窗口尺寸与浮层边距规范（主窗口、Bot 独立窗口、设置窗口共用，杜绝边距不一致）
enum WindowLayout {
    /// 顶部浮动栏（Bot 胶囊 / 设置分页 / 右上角按钮）与底部输入框共用的垂直外边距
    static let edgeVerticalInset: CGFloat = 14
    /// 顶部右侧按钮与底部输入框共用的水平外边距
    static let edgeHorizontalInset: CGFloat = 16
    /// 顶部玻璃胶囊与底部输入框单行高度（严格等高）
    static let controlHeight: CGFloat = DS.Control.capsuleHeight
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
