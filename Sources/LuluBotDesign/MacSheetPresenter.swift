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

/// Mac Sheet 的响应式尺寸档位：按父窗口尺寸在上下限之间等比伸缩
public struct MacSheetSizing: Equatable, Sendable {
    /// 宽度相对父窗口内容宽度的比例
    public let widthRatio: CGFloat
    /// 最小宽度
    public let minWidth: CGFloat
    /// 最大宽度
    public let maxWidth: CGFloat
    /// 最小高度（仅作高度上限下限，短内容仍保持自然紧凑）
    public let minHeight: CGFloat
    /// 高度相对父窗口内容高度的比例
    public let heightRatio: CGFloat
    /// 最大高度
    public let maxHeight: CGFloat

    public init(
        widthRatio: CGFloat,
        minWidth: CGFloat,
        maxWidth: CGFloat,
        minHeight: CGFloat,
        heightRatio: CGFloat = DS.Layout.sheetHeightRatio,
        maxHeight: CGFloat = DS.Layout.sheetMaxHeight
    ) {
        self.widthRatio = widthRatio
        self.minWidth = minWidth
        self.maxWidth = maxWidth
        self.minHeight = minHeight
        self.heightRatio = heightRatio
        self.maxHeight = maxHeight
    }

    /// 阅读 / 详情档：文本详情、划词 / 引用原文、Bot 互聊全文、回复过程步骤、已提交交互卡片详情
    public static let detail = MacSheetSizing(
        widthRatio: DS.Layout.detailSheetWidthRatio,
        minWidth: DS.Layout.detailSheetMinWidth,
        maxWidth: DS.Layout.detailSheetMaxWidth,
        minHeight: DS.Layout.detailSheetMinHeight
    )

    /// 表单 / 信息档：Bot 详情、项目信息、快捷键一览
    public static let form = MacSheetSizing(
        widthRatio: DS.Layout.formSheetWidthRatio,
        minWidth: DS.Layout.formSheetMinWidth,
        maxWidth: DS.Layout.formSheetMaxWidth,
        minHeight: DS.Layout.formSheetMinHeight
    )

    /// 紧凑对话框档：新建项目
    public static let compact = MacSheetSizing(
        widthRatio: DS.Layout.compactSheetWidthRatio,
        minWidth: DS.Layout.compactSheetMinWidth,
        maxWidth: DS.Layout.compactSheetMaxWidth,
        minHeight: DS.Layout.compactSheetMinHeight
    )
}

/// Mac 居中 Sheet 的统一尺寸计算：按父窗口尺寸与档位比例动态伸缩并保留安全边距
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

    /// 按档位与父窗口尺寸计算 Sheet 宽高：比例伸缩并夹在上下限之间，再受父窗口安全边距封顶
    public static func size(for sizing: MacSheetSizing, parentSize: CGSize) -> CGSize {
        guard parentSize.width > 0, parentSize.height > 0 else {
            return CGSize(width: sizing.minWidth, height: sizing.minHeight)
        }
        let margin = DS.Layout.sheetParentMargin
        let availableWidth = max(1, parentSize.width - margin * 2)
        let availableHeight = max(1, parentSize.height - margin * 2)
        let targetWidth = min(max(parentSize.width * sizing.widthRatio, sizing.minWidth), sizing.maxWidth)
        let targetHeight = min(max(parentSize.height * sizing.heightRatio, sizing.minHeight), sizing.maxHeight)
        let width = max(min(targetWidth, availableWidth).rounded(.down), 1)
        let height = max(min(targetHeight, availableHeight).rounded(.down), 1)
        return CGSize(width: width, height: height)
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
    private let sizing: MacSheetSizing
    private let contentBuilder: @MainActor (MacSheetContext) -> AnyView
    private let onDismiss: (() -> Void)?
    private let previousFirstResponder: NSResponder?
    private let hostingController = NSHostingController(rootView: AnyView(EmptyView()))
    private var sheetWindow: MacSheetWindow?
    private var dismissMonitor: MacSheetBackdropDismissMonitor?
    private var contextSize: CGSize = .zero
    private var didFinish = false
    private var isDismissing = false

    private init(
        parentWindow: NSWindow,
        sizing: MacSheetSizing,
        onDismiss: (() -> Void)?,
        contentBuilder: @escaping @MainActor (MacSheetContext) -> AnyView
    ) {
        self.parentWindow = parentWindow
        self.sizing = sizing
        self.onDismiss = onDismiss
        self.previousFirstResponder = parentWindow.firstResponder
        self.contentBuilder = contentBuilder
        super.init()
    }

    /// 在指定父窗口上呈现居中 Sheet；返回句柄用于主动关闭
    @discardableResult
    public static func present<Content: View>(
        on parentWindow: NSWindow,
        sizing: MacSheetSizing,
        onDismiss: (() -> Void)? = nil,
        @ViewBuilder content: @escaping (MacSheetContext) -> Content
    ) -> MacSheetPresenter {
        let presenter = MacSheetPresenter(
            parentWindow: parentWindow,
            sizing: sizing,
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
        stopObservingParent()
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
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(parentWindowDidResize),
            name: NSWindow.didResizeNotification,
            object: parentWindow
        )
        parentWindow.beginSheet(sheet) { [weak self] _ in self?.finishDismiss() }
    }

    private func makeContext() -> MacSheetContext {
        let size = MacSheetLayout.size(
            for: sizing,
            parentSize: MacSheetLayout.parentContentSize(of: parentWindow)
        )
        contextSize = size
        return MacSheetContext(width: size.width, maxHeight: size.height) { [weak self] in self?.dismiss() }
    }

    /// 父窗口尺寸变化时按新尺寸重算内容与 Sheet 尺寸，短内容保持自然紧凑高度
    @objc private func parentWindowDidResize() {
        guard !isDismissing, !didFinish, let sheet = sheetWindow else { return }
        let nextLayout = MacSheetLayout.size(
            for: sizing,
            parentSize: MacSheetLayout.parentContentSize(of: parentWindow)
        )
        guard nextLayout != contextSize else { return }
        let context = makeContext()
        let nextSize = fittedSize(root: contentBuilder(context), context: context)
        let current = sheet.contentLayoutRect.size
        guard abs(nextSize.width - current.width) >= 0.5 || abs(nextSize.height - current.height) >= 0.5 else { return }
        sheet.setContentSize(nextSize)
    }

    private func fittedSize(root: AnyView, context: MacSheetContext) -> CGSize {
        hostingController.rootView = root
        hostingController.view.invalidateIntrinsicContentSize()
        let fitting = hostingController.sizeThatFits(in: CGSize(width: context.width, height: context.maxHeight))
        let width = min(max(fitting.width, 1), context.width)
        let height = min(max(fitting.height, 1), context.maxHeight)
        return CGSize(width: width, height: height)
    }

    private func stopObservingParent() {
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResizeNotification, object: parentWindow)
    }

    private func finishDismiss() {
        guard !didFinish else { return }
        didFinish = true
        stopObservingParent()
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

    isolated deinit {
        NotificationCenter.default.removeObserver(self)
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
