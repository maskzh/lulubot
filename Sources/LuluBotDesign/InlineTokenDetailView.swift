import LuluBotCore
import SwiftUI
#if os(macOS)
import AppKit
#endif

/// 文本型内联标签（`.selection` / `.quote`）的共享原文浮层（Mac 与 iOS 共用，支持滚动、选字与一键拷贝）
public struct InlineTokenDetailView: View {
    public let token: InlineToken
    public let text: String
    @State private var copied = false

    public init(token: InlineToken, text: String) {
        self.token = token
        self.text = text
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.xl) {
            HStack(spacing: DS.Spacing.sm) {
                Image(systemName: token.symbol)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(DS.SemanticColor.color(for: token.kind))
                Text(token.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: DS.Spacing.sm)
                Button {
                    copyToPasteboard(text)
                    copied = true
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.subheadline)
                        .foregroundStyle(copied ? BrandTheme.accent : .secondary)
                        .frame(width: DS.Control.smallIconButtonSize, height: DS.Control.smallIconButtonSize)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .hoverIconButton()
                .help(L("拷贝原文", "Copy Text"))
                .accessibilityLabel(L("拷贝原文", "Copy Text"))
            }

            ScrollView {
                Text(text)
                    .font(.body)
                    .lineSpacing(DS.Typography.lineSpacing)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(maxHeight: DS.Layout.popoverMaxHeight)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, DS.Spacing.xxl)
        .padding(.vertical, DS.Layout.popoverVerticalPadding)
        .frame(idealWidth: DS.Layout.popoverWidth, maxWidth: DS.Layout.popoverWidth)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// 原文浮层在屏幕坐标系（Y 向上递增）下的定位算法：
/// - 支持与锚点右对齐（用户消息气泡）或左对齐（输入框内胶囊）；
/// - 优先贴在锚点下方（或上方），放不下时自动翻转，并钳制在可见屏幕边界内。
public enum InlineTokenDetailPopoverLayout {
    /// 水平对齐方式
    public enum HorizontalAlignment: Sendable {
        case trailing
        case leading
    }

    /// 首选弹出方向
    public enum PreferredEdge: Sendable {
        case below
        case above
    }

    /// 浮层与锚点之间的默认垂直间距（pt）
    public static let defaultGap: CGFloat = DS.Spacing.sm
    /// 浮层距离屏幕可见边缘的最小安全边距（pt）
    public static let screenEdgeMargin: CGFloat = DS.Spacing.md

    public static func panelFrame(
        anchorRect: CGRect,
        panelSize: CGSize,
        visibleScreen: CGRect,
        alignment: HorizontalAlignment = .trailing,
        preferredEdge: PreferredEdge = .below,
        gap: CGFloat = defaultGap,
        edgeMargin: CGFloat = screenEdgeMargin
    ) -> CGRect {
        let rawX: CGFloat = switch alignment {
        case .trailing: anchorRect.maxX - panelSize.width
        case .leading: anchorRect.minX
        }
        let minX = visibleScreen.minX + edgeMargin
        let maxX = max(minX, visibleScreen.maxX - edgeMargin - panelSize.width)
        let x = min(max(rawX, minX), maxX)

        let belowY = anchorRect.minY - gap - panelSize.height
        let aboveY = anchorRect.maxY + gap
        let minY = visibleScreen.minY + edgeMargin
        let maxY = max(minY, visibleScreen.maxY - edgeMargin - panelSize.height)

        let rawY: CGFloat = switch preferredEdge {
        case .below: belowY >= minY ? belowY : aboveY
        case .above: aboveY <= maxY ? aboveY : belowY
        }
        let y = min(max(rawY, minY), maxY)
        return CGRect(x: x.rounded(), y: y.rounded(), width: panelSize.width, height: panelSize.height)
    }
}

#if os(macOS)
/// macOS 无三角 Liquid Glass 文本详情浮层管理器：
/// - 解决原生 `NSPopover` 始终按锚点居中、无法与右对齐用户气泡严丝合缝对齐的问题；
/// - 复用于已发送用户气泡（右对齐气泡）与输入框内胶囊（对齐胶囊上方）；
/// - 面板可成为 key 窗口以支持文本划选与 `⌘C`，点击外部、按 Esc 或父窗口失活自动收起。
@MainActor
public final class InlineTokenDetailPresenter {
    public static let shared = InlineTokenDetailPresenter()

    /// 虚拟键码：Escape
    private static let keyCodeEscape: UInt16 = 53
    /// 同胶囊刚因外部点击收起后防重复重开的去抖窗口（秒）
    private static let toggleDebounceInterval: TimeInterval = 0.25

    private var panel: DetailPanel?
    private weak var parentWindow: NSWindow?
    private var currentTokenId: String?
    private var lastDismissedTokenId: String?
    private var lastDismissedAt: TimeInterval = 0
    private var localMonitor: Any?
    private var globalMonitor: Any?
    private var windowObserver: NSObjectProtocol?

    private init() {}

    /// 切换展示（同 tokenId 再次点击即收起；否则展示并按指定对齐方式定位）
    public func toggle(
        token: InlineToken,
        text: String,
        anchorScreenRect: CGRect,
        in parentWindow: NSWindow,
        alignment: InlineTokenDetailPopoverLayout.HorizontalAlignment = .trailing,
        preferredEdge: InlineTokenDetailPopoverLayout.PreferredEdge = .below
    ) {
        if currentTokenId == token.id, panel?.isVisible == true {
            dismiss()
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        if lastDismissedTokenId == token.id, now - lastDismissedAt < Self.toggleDebounceInterval {
            lastDismissedTokenId = nil
            return
        }
        show(
            token: token,
            text: text,
            anchorScreenRect: anchorScreenRect,
            in: parentWindow,
            alignment: alignment,
            preferredEdge: preferredEdge
        )
    }

    public func show(
        token: InlineToken,
        text: String,
        anchorScreenRect: CGRect,
        in parentWindow: NSWindow,
        alignment: InlineTokenDetailPopoverLayout.HorizontalAlignment = .trailing,
        preferredEdge: InlineTokenDetailPopoverLayout.PreferredEdge = .below
    ) {
        dismiss()

        let content = InlineTokenDetailView(token: token, text: text)
            .frame(width: DS.Layout.popoverWidth)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: DS.Popover.cornerRadius, style: .continuous))
            // 留出少量外边距避免 Liquid Glass 阴影被无边框面板裁切
            .padding(DS.Spacing.xs)

        let hosting = NSHostingView(rootView: content)
        hosting.invalidateIntrinsicContentSize()
        hosting.layoutSubtreeIfNeeded()
        let fittingSize = hosting.fittingSize
        guard fittingSize.width > 0, fittingSize.height > 0 else { return }

        // 补偿外层阴影留白，让可见玻璃卡片的右/左边缘严格对齐锚点
        let shadowInset = DS.Spacing.xs
        let adjustedAnchor = CGRect(
            x: anchorScreenRect.minX - shadowInset,
            y: anchorScreenRect.minY + shadowInset,
            width: anchorScreenRect.width + shadowInset * 2,
            height: anchorScreenRect.height - shadowInset * 2
        )
        let screen = parentWindow.screen
            ?? NSScreen.screens.first { $0.frame.contains(anchorScreenRect.origin) }
            ?? NSScreen.main
        let visibleFrame = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let frame = InlineTokenDetailPopoverLayout.panelFrame(
            anchorRect: adjustedAnchor,
            panelSize: fittingSize,
            visibleScreen: visibleFrame,
            alignment: alignment,
            preferredEdge: preferredEdge
        )

        let created = DetailPanel(contentView: hosting, frame: frame)
        self.panel = created
        self.parentWindow = parentWindow
        self.currentTokenId = token.id

        parentWindow.addChildWindow(created, ordered: .above)
        created.makeKeyAndOrderFront(nil)
        installDismissMonitors()
    }

    public func dismiss() {
        removeDismissMonitors()
        if let tokenId = currentTokenId {
            lastDismissedTokenId = tokenId
            lastDismissedAt = ProcessInfo.processInfo.systemUptime
        }
        if let panel, let parentWindow {
            parentWindow.removeChildWindow(panel)
        }
        panel?.orderOut(nil)
        panel = nil
        parentWindow = nil
        currentTokenId = nil
    }

    private func installDismissMonitors() {
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown, .scrollWheel]) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, let panel = self.panel, panel.isVisible else { return }
                switch event.type {
                case .keyDown:
                    if event.keyCode == Self.keyCodeEscape {
                        self.dismiss()
                    }
                case .leftMouseDown, .rightMouseDown:
                    if event.window !== panel {
                        self.dismiss()
                    }
                case .scrollWheel:
                    if event.window !== panel {
                        self.dismiss()
                    }
                default:
                    break
                }
            }
            return event
        }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated { self?.dismiss() }
        }
        if let parentWindow {
            windowObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification,
                object: parentWindow,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.dismiss() }
            }
        }
    }

    private func removeDismissMonitors() {
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
            self.localMonitor = nil
        }
        if let globalMonitor {
            NSEvent.removeMonitor(globalMonitor)
            self.globalMonitor = nil
        }
        if let windowObserver {
            NotificationCenter.default.removeObserver(windowObserver)
            self.windowObserver = nil
        }
    }

    private final class DetailPanel: NSPanel {
        init(contentView: NSView, frame: CGRect) {
            super.init(
                contentRect: frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            isFloatingPanel = true
            backgroundColor = .clear
            isOpaque = false
            hasShadow = false
            hidesOnDeactivate = true
            isMovable = false
            self.contentView = contentView
        }

        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { false }
    }
}

/// 零开销宿主坐标探针：贴在用户气泡背景上，用于把气泡 frame 精确换算到屏幕坐标
struct WindowAnchorProbe: NSViewRepresentable {
    final class Box {
        weak var view: NSView?
    }

    let box: Box

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        box.view = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        box.view = nsView
    }
}
#endif
