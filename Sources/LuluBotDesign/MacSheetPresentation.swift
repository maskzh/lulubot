#if os(macOS)
import AppKit
import SwiftUI

// MARK: - SwiftUI 入口

extension View {
    /// 在 Mac 上以窗口级居中 Sheet 呈现内容（不依赖所在 NSHostingView 承载 sheet，适合 NSTableView cell 等复用宿主）
    func macWindowSheet<SheetContent: View>(
        isPresented: Binding<Bool>,
        sizing: MacSheetSizing,
        @ViewBuilder content: @escaping (MacSheetContext) -> SheetContent
    ) -> some View {
        modifier(MacWindowSheetModifier(
            isPresented: isPresented,
            sizing: sizing,
            sheetContent: content
        ))
    }

    /// 让 Mac 原生 `.sheet(isPresented:)` 按父窗口尺寸与档位动态伸缩并支持点击遮罩关闭
    public func macSheet<SheetContent: View>(
        isPresented: Binding<Bool>,
        sizing: MacSheetSizing,
        @ViewBuilder content: @escaping (CGSize) -> SheetContent
    ) -> some View {
        modifier(MacNativeSheetModifier(
            isPresented: isPresented,
            sizing: sizing,
            sheetContent: content
        ))
    }

    /// 让 Mac 原生 `.sheet(item:)` 按父窗口尺寸与档位动态伸缩并支持点击遮罩关闭；
    /// 依托原生 item 快照在退场动画期间保持内容不提前消失
    public func macSheet<Item: Identifiable, SheetContent: View>(
        item: Binding<Item?>,
        sizing: MacSheetSizing,
        @ViewBuilder content: @escaping (Item, CGSize) -> SheetContent
    ) -> some View {
        modifier(MacNativeItemSheetModifier(
            item: item,
            sizing: sizing,
            sheetContent: content
        ))
    }
}

private struct MacWindowSheetModifier<SheetContent: View>: ViewModifier {
    @Binding var isPresented: Bool
    let sizing: MacSheetSizing
    let sheetContent: (MacSheetContext) -> SheetContent

    func body(content: Content) -> some View {
        content.background(MacWindowSheetAnchorView(
            isPresented: $isPresented,
            sizing: sizing,
            sheetContent: sheetContent
        ))
    }
}

private struct MacWindowSheetAnchorView<SheetContent: View>: NSViewRepresentable {
    @Binding var isPresented: Bool
    let sizing: MacSheetSizing
    let sheetContent: (MacSheetContext) -> SheetContent

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> AnchorView {
        let view = AnchorView()
        view.onWindowChange = { [weak coordinator = context.coordinator] window in
            coordinator?.windowDidChange(window)
        }
        return view
    }

    func updateNSView(_ view: AnchorView, context: Context) {
        let coordinator = context.coordinator
        coordinator.isPresented = isPresented
        coordinator.binding = $isPresented
        coordinator.request = SheetRequest(sizing: sizing) { context in
            AnyView(sheetContent(context))
        }
        coordinator.windowDidChange(view.window)
    }

    static func dismantleNSView(_ nsView: AnchorView, coordinator: Coordinator) {
        coordinator.tearDown()
    }

    /// 窗口级 Sheet 的呈现请求
    struct SheetRequest {
        let sizing: MacSheetSizing
        let content: @MainActor (MacSheetContext) -> AnyView
    }

    @MainActor
    final class Coordinator {
        weak var window: NSWindow?
        var isPresented = false
        var binding: Binding<Bool>?
        var request: SheetRequest?
        private var presenter: MacSheetPresenter?

        func windowDidChange(_ next: NSWindow?) {
            window = next
            sync()
        }

        func sync() {
            if isPresented {
                guard presenter == nil, let window, let request else { return }
                presenter = MacSheetPresenter.present(
                    on: window,
                    sizing: request.sizing,
                    onDismiss: { [weak self] in
                        guard let self else { return }
                        self.presenter = nil
                        if self.binding?.wrappedValue == true {
                            self.binding?.wrappedValue = false
                        }
                    },
                    content: { context in
                        request.content(context)
                    }
                )
            } else if let presenter {
                self.presenter = nil
                presenter.dismiss()
            }
        }

        func tearDown() {
            window = nil
            binding = nil
            request = nil
            // Sheet 由窗口级呈现器保活到用户关闭，避免单元格宿主复用或销毁时误关
        }
    }

    final class AnchorView: NSView {
        var onWindowChange: ((NSWindow?) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onWindowChange?(window)
        }
    }
}

/// 触发视图所在父窗口的弱引用盒子（不刷新 SwiftUI 状态）
private final class MacParentWindowBox {
    weak var window: NSWindow?
}

/// 只记录所在父窗口的轻量锚点：不注册通知、不触发视图刷新，Sheet 打开时同步读取最新父窗口尺寸
private struct MacParentWindowAnchor: NSViewRepresentable {
    let box: MacParentWindowBox

    func makeNSView(context: Context) -> AnchorView {
        let view = AnchorView()
        view.box = box
        return view
    }

    func updateNSView(_ view: AnchorView, context: Context) {
        view.box = box
    }

    final class AnchorView: NSView {
        var box: MacParentWindowBox?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            box?.window = window
        }
    }
}

private struct MacNativeSheetModifier<SheetContent: View>: ViewModifier {
    @Binding var isPresented: Bool
    let sizing: MacSheetSizing
    let sheetContent: (CGSize) -> SheetContent
    @State private var anchorBox = MacParentWindowBox()

    func body(content: Content) -> some View {
        content
            .background(MacParentWindowAnchor(box: anchorBox))
            .sheet(isPresented: $isPresented) {
                MacNativeSheetHost(
                    isPresented: $isPresented,
                    sizing: sizing,
                    fallbackParent: anchorBox.window,
                    sheetContent: sheetContent
                )
            }
    }
}

private struct MacNativeItemSheetModifier<Item: Identifiable, SheetContent: View>: ViewModifier {
    @Binding var item: Item?
    let sizing: MacSheetSizing
    let sheetContent: (Item, CGSize) -> SheetContent
    @State private var anchorBox = MacParentWindowBox()

    func body(content: Content) -> some View {
        let isPresented = Binding(
            get: { item != nil },
            set: { if !$0 { item = nil } }
        )
        content
            .background(MacParentWindowAnchor(box: anchorBox))
            .sheet(item: $item) { currentItem in
                MacNativeSheetHost(
                    isPresented: isPresented,
                    sizing: sizing,
                    fallbackParent: anchorBox.window
                ) { size in
                    sheetContent(currentItem, size)
                }
            }
    }
}

/// 原生 `.sheet` 内部宿主：打开瞬间同步读取父窗口尺寸，打开期间随父窗口缩放实时更新
private struct MacNativeSheetHost<SheetContent: View>: View {
    @Binding var isPresented: Bool
    let sizing: MacSheetSizing
    let fallbackParent: NSWindow?
    let sheetContent: (CGSize) -> SheetContent
    @State private var parentSize: CGSize

    init(
        isPresented: Binding<Bool>,
        sizing: MacSheetSizing,
        fallbackParent: NSWindow?,
        @ViewBuilder sheetContent: @escaping (CGSize) -> SheetContent
    ) {
        self._isPresented = isPresented
        self.sizing = sizing
        self.fallbackParent = fallbackParent
        self.sheetContent = sheetContent
        _parentSize = State(initialValue: fallbackParent.map(MacSheetLayout.parentContentSize(of:)) ?? .zero)
    }

    var body: some View {
        // 先读取 parentSize 建立 SwiftUI 依赖，避免 `??` 短路导致父窗口缩放时 body 不重算
        let tracked = parentSize
        let liveParentSize = fallbackParent.map(MacSheetLayout.parentContentSize(of:)) ?? tracked
        let size = MacSheetLayout.size(for: sizing, parentSize: liveParentSize)
        sheetContent(size)
            .frame(width: size.width)
            .background(MacSheetWindowProbe(
                isPresented: $isPresented,
                fallbackParent: fallbackParent,
                parentSize: $parentSize
            ))
    }
}

/// 原生 `.sheet` 内部窗口探针：打开期间监听父窗口缩放、同步最新父窗口尺寸并承载点击遮罩关闭
private struct MacSheetWindowProbe: NSViewRepresentable {
    @Binding var isPresented: Bool
    let fallbackParent: NSWindow?
    @Binding var parentSize: CGSize

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.onWindowChange = { [weak coordinator = context.coordinator] window in
            coordinator?.windowDidChange(window)
        }
        return view
    }

    func updateNSView(_ view: ProbeView, context: Context) {
        let coordinator = context.coordinator
        coordinator.isPresented = isPresented
        coordinator.fallbackParent = fallbackParent
        coordinator.parentSize = $parentSize
        coordinator.dismiss = { isPresented = false }
        coordinator.windowDidChange(view.window)
    }

    static func dismantleNSView(_ nsView: ProbeView, coordinator: Coordinator) {
        coordinator.tearDown()
    }

    @MainActor
    final class Coordinator: NSObject {
        weak var window: NSWindow?
        var isPresented = false
        weak var fallbackParent: NSWindow?
        var parentSize: Binding<CGSize>?
        var dismiss: (() -> Void)?
        private weak var observedParent: NSWindow?
        private var monitor: MacSheetBackdropDismissMonitor?

        func windowDidChange(_ next: NSWindow?) {
            window = next
            syncBackdrop()
            syncParentObserver()
            report()
            if window?.sheetParent == nil, fallbackParent == nil {
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.syncParentObserver()
                        self.report()
                    }
                }
            }
        }

        func syncBackdrop() {
            guard isPresented, let window else {
                monitor?.stop()
                monitor = nil
                return
            }
            guard monitor == nil else { return }
            monitor = MacSheetBackdropDismissMonitor(sheetWindow: window) { [weak self] in
                guard let self else { return }
                self.monitor?.stop()
                self.monitor = nil
                self.isPresented = false
                self.dismiss?()
            }
        }

        func syncParentObserver() {
            guard isPresented, let parent = window?.sheetParent ?? fallbackParent else {
                stopObservingParent()
                return
            }
            guard observedParent !== parent else { return }
            stopObservingParent()
            observedParent = parent
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(parentDidResize),
                name: NSWindow.didResizeNotification,
                object: parent
            )
            report()
        }

        @objc private func parentDidResize() {
            report()
        }

        private func report() {
            guard let parent = window?.sheetParent ?? fallbackParent, let parentSize else { return }
            let next = MacSheetLayout.parentContentSize(of: parent)
            guard parentSize.wrappedValue != next else { return }
            DispatchQueue.main.async { [parentSize] in
                MainActor.assumeIsolated {
                    if parentSize.wrappedValue != next {
                        parentSize.wrappedValue = next
                    }
                }
            }
        }

        private func stopObservingParent() {
            if let observedParent {
                NotificationCenter.default.removeObserver(self, name: NSWindow.didResizeNotification, object: observedParent)
            }
            observedParent = nil
        }

        func tearDown() {
            stopObservingParent()
            monitor?.stop()
            monitor = nil
            window = nil
            fallbackParent = nil
            parentSize = nil
            dismiss = nil
        }

        isolated deinit {
            NotificationCenter.default.removeObserver(self)
        }
    }

    final class ProbeView: NSView {
        var onWindowChange: ((NSWindow?) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onWindowChange?(window)
        }
    }
}
#endif
