#if os(macOS)
import AppKit
import LuluBotCore
import SwiftUI

// MARK: - Mac 窗口级居中 Sheet

/// Mac Sheet 内容拿到的尺寸约束与关闭动作（已按父窗口尺寸封顶）
public struct MacSheetContext {
    /// 内容可用宽度
    public let width: CGFloat
    /// 内容可用最大高度
    public let maxHeight: CGFloat
    /// 关闭当前 Sheet
    public let close: () -> Void

    public init(width: CGFloat, maxHeight: CGFloat, close: @escaping () -> Void) {
        self.width = width
        self.maxHeight = maxHeight
        self.close = close
    }
}

/// Mac 居中 Sheet 的统一尺寸计算：按父窗口内容尺寸封顶理想宽高并保留安全边距
public enum MacSheetLayout {
    /// 父窗口内容区尺寸（用于 Sheet 宽高封顶）
    @MainActor
    public static func parentContentSize(of window: NSWindow) -> CGSize {
        let layout = window.contentLayoutRect
        if layout.width > 0, layout.height > 0 { return layout.size }
        let content = window.contentRect(forFrameRect: window.frame)
        if content.width > 0, content.height > 0 { return content.size }
        return window.frame.size
    }

    /// 计算 Sheet 可用宽高：宽度不超过父窗口可用宽度，高度同时受 maxHeight、父窗口比例与安全边距约束
    public static func constrainedSize(
        idealWidth: CGFloat,
        maxHeight: CGFloat,
        parentSize: CGSize,
        heightRatio: CGFloat = 1
    ) -> CGSize {
        guard parentSize.width > 0, parentSize.height > 0 else {
            return CGSize(width: idealWidth, height: maxHeight)
        }
        let margin = DS.Layout.sheetParentMargin
        let availableWidth = max(0, parentSize.width - margin * 2)
        let availableHeight = max(0, parentSize.height - margin * 2)
        let ratioLimitedHeight = max(0, parentSize.height * heightRatio)
        let width = min(idealWidth, availableWidth)
        let height = min(maxHeight, availableHeight, ratioLimitedHeight)
        return CGSize(width: max(width, 1), height: max(height, 1))
    }
}

/// Mac Sheet 右上角统一关闭按钮（SheetHeader 与详情 Sheet 共用）
public struct MacSheetCloseButton: View {
    let action: () -> Void

    public init(action: @escaping () -> Void) {
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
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
}

/// 窗口级 Sheet 呈现器：基于 `NSWindow.beginSheet` + `NSHostingController`，同时服务 SwiftUI 入口与纯 AppKit 入口；
/// 不把 SwiftUI `.sheet` 挂到 NSTableView cell 的 NSHostingView 上，避免滚动复用丢状态或宿主异常。
@MainActor
public final class MacSheetPresenter: NSObject {
    /// 每个父窗口同时只保留一个活跃 Sheet
    private static var active: [ObjectIdentifier: MacSheetPresenter] = [:]

    private let parentWindow: NSWindow
    private let idealWidth: CGFloat
    private let maxHeight: CGFloat
    private let heightRatio: CGFloat
    private let contentBuilder: @MainActor (MacSheetContext) -> AnyView
    private let onDismiss: (() -> Void)?
    private let previousFirstResponder: NSResponder?
    private let hostingController = NSHostingController(rootView: AnyView(EmptyView()))
    private var sheetWindow: MacSheetWindow?
    private var dismissMonitor: MacSheetBackdropDismissMonitor?
    private var didFinish = false
    private var isDismissing = false

    private init(
        parentWindow: NSWindow,
        idealWidth: CGFloat,
        maxHeight: CGFloat,
        heightRatio: CGFloat,
        onDismiss: (() -> Void)?,
        contentBuilder: @escaping @MainActor (MacSheetContext) -> AnyView
    ) {
        self.parentWindow = parentWindow
        self.idealWidth = idealWidth
        self.maxHeight = maxHeight
        self.heightRatio = heightRatio
        self.onDismiss = onDismiss
        self.previousFirstResponder = parentWindow.firstResponder
        self.contentBuilder = contentBuilder
        super.init()
    }

    /// 在指定父窗口上呈现居中 Sheet；返回句柄用于主动关闭
    @discardableResult
    public static func present<Content: View>(
        on parentWindow: NSWindow,
        width: CGFloat,
        maxHeight: CGFloat,
        heightRatio: CGFloat = 1,
        onDismiss: (() -> Void)? = nil,
        @ViewBuilder content: @escaping (MacSheetContext) -> Content
    ) -> MacSheetPresenter {
        let presenter = MacSheetPresenter(
            parentWindow: parentWindow,
            idealWidth: width,
            maxHeight: maxHeight,
            heightRatio: heightRatio,
            onDismiss: onDismiss,
            contentBuilder: { context in AnyView(content(context)) }
        )
        presenter.show()
        return presenter
    }

    /// 关闭 Sheet（完成回调里恢复第一响应者并通知调用方）
    public func dismiss() {
        guard !isDismissing, !didFinish, let sheet = sheetWindow else { return }
        isDismissing = true
        dismissMonitor?.stop()
        dismissMonitor = nil
        parentWindow.endSheet(sheet)
    }

    private func show() {
        if let existing = Self.active[ObjectIdentifier(parentWindow)] {
            existing.dismiss()
        }
        let context = makeContext()
        let size = fittedSize(root: contentBuilder(context), context: context)
        let rect = NSRect(origin: .zero, size: size)
        let sheet = MacSheetWindow(
            contentRect: rect,
            styleMask: [.titled, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        sheet.titleVisibility = .hidden
        sheet.titlebarAppearsTransparent = true
        sheet.isMovable = false
        sheet.isMovableByWindowBackground = false
        sheet.isReleasedWhenClosed = false
        sheet.backgroundColor = DS.Surface.pageBackgroundNSColor
        sheet.standardWindowButton(.closeButton)?.isHidden = true
        sheet.standardWindowButton(.miniaturizeButton)?.isHidden = true
        sheet.standardWindowButton(.zoomButton)?.isHidden = true
        hostingController.view.frame = rect
        sheet.contentViewController = hostingController
        sheet.setContentSize(size)
        sheet.onCancel = { [weak self] in self?.dismiss() }
        sheetWindow = sheet
        Self.active[ObjectIdentifier(parentWindow)] = self
        dismissMonitor = MacSheetBackdropDismissMonitor(sheetWindow: sheet) { [weak self] in self?.dismiss() }
        parentWindow.beginSheet(sheet) { [weak self] _ in self?.finishDismiss() }
    }

    private func makeContext() -> MacSheetContext {
        let size = MacSheetLayout.constrainedSize(
            idealWidth: idealWidth,
            maxHeight: maxHeight,
            parentSize: MacSheetLayout.parentContentSize(of: parentWindow),
            heightRatio: heightRatio
        )
        return MacSheetContext(width: size.width, maxHeight: size.height) { [weak self] in self?.dismiss() }
    }

    private func fittedSize(root: AnyView, context: MacSheetContext) -> CGSize {
        hostingController.rootView = root
        hostingController.view.invalidateIntrinsicContentSize()
        hostingController.view.layoutSubtreeIfNeeded()
        let fitting = hostingController.view.fittingSize
        let width = min(max(fitting.width, 1), context.width)
        let height = min(max(fitting.height, 1), context.maxHeight)
        return CGSize(width: width, height: height)
    }

    private func finishDismiss() {
        guard !didFinish else { return }
        didFinish = true
        dismissMonitor?.stop()
        dismissMonitor = nil
        sheetWindow = nil
        let key = ObjectIdentifier(parentWindow)
        if Self.active[key] === self { Self.active.removeValue(forKey: key) }
        parentWindow.makeKey()
        if let previousFirstResponder,
           let view = previousFirstResponder as? NSView,
           view.window === parentWindow {
            parentWindow.makeFirstResponder(previousFirstResponder)
        }
        onDismiss?()
    }
}

/// 承载 Sheet 弹窗的窗口：Esc 走取消动作关闭 Sheet
private final class MacSheetWindow: NSWindow {
    var onCancel: (() -> Void)?

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }
}

/// Mac Sheet 点击外遮罩关闭的共享局部事件监听（SwiftUI `.sheet` 与 `MacSheetPresenter` 共用）
@MainActor
final class MacSheetBackdropDismissMonitor {
    private var monitor: Any?
    private weak var sheetWindow: NSWindow?
    private var onDismiss: (() -> Void)?

    init(sheetWindow: NSWindow, onDismiss: @escaping () -> Void) {
        self.sheetWindow = sheetWindow
        self.onDismiss = onDismiss
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            var shouldConsume = false
            MainActor.assumeIsolated {
                guard let self, let sheetWindow = self.sheetWindow else { return }
                guard Self.shouldDismiss(event: event, sheetWindow: sheetWindow) else { return }
                let dismiss = self.onDismiss
                self.stop()
                dismiss?()
                shouldConsume = true
            }
            return shouldConsume ? nil : event
        }
    }

    /// 判定一次鼠标按下是否应关闭 Sheet 并吞掉事件：
    /// Sheet 可见、没有嵌套 Sheet / 确认框（`attachedSheet == nil`）、事件落在父窗口且屏幕坐标在 Sheet 外
    static func shouldDismiss(event: NSEvent, sheetWindow: NSWindow) -> Bool {
        guard sheetWindow.isVisible,
              sheetWindow.attachedSheet == nil,
              let parent = sheetWindow.sheetParent,
              event.window === parent else { return false }
        let point = parent.convertToScreen(NSRect(origin: event.locationInWindow, size: .zero)).origin
        return !sheetWindow.frame.contains(point)
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        onDismiss = nil
        sheetWindow = nil
    }

    isolated deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
    }
}

#endif
