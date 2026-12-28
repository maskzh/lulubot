#if os(macOS)
import AppKit
import SwiftUI

// MARK: - SwiftUI 入口

extension View {
    /// 在 Mac 上以窗口级居中 Sheet 呈现内容（不依赖所在 NSHostingView 承载 sheet，适合 NSTableView cell 等复用宿主）
    func macWindowSheet<SheetContent: View>(
        isPresented: Binding<Bool>,
        width: CGFloat,
        maxHeight: CGFloat,
        heightRatio: CGFloat = 1,
        @ViewBuilder content: @escaping (MacSheetContext) -> SheetContent
    ) -> some View {
        modifier(MacWindowSheetModifier(
            isPresented: isPresented,
            width: width,
            maxHeight: maxHeight,
            heightRatio: heightRatio,
            sheetContent: content
        ))
    }

    /// 让 Mac 原生 `.sheet` 支持点击 Sheet 外遮罩关闭（挂在 sheet 内容根视图上）
    public func macSheetBackdropDismiss(isPresented: Binding<Bool>) -> some View {
        modifier(MacSheetBackdropDismissModifier(isPresented: isPresented))
    }

    /// 让 Mac 原生 `.sheet` 按父窗口尺寸封顶内容宽高并支持点击遮罩关闭
    public func macSheet<SheetContent: View>(
        isPresented: Binding<Bool>,
        idealWidth: CGFloat,
        maxHeight: CGFloat,
        heightRatio: CGFloat = 1,
        @ViewBuilder content: @escaping (CGSize) -> SheetContent
    ) -> some View {
        modifier(MacNativeSheetModifier(
            isPresented: isPresented,
            idealWidth: idealWidth,
            maxHeight: maxHeight,
            heightRatio: heightRatio,
            sheetContent: content
        ))
    }
}

private struct MacWindowSheetModifier<SheetContent: View>: ViewModifier {
    @Binding var isPresented: Bool
    let width: CGFloat
    let maxHeight: CGFloat
    let heightRatio: CGFloat
    let sheetContent: (MacSheetContext) -> SheetContent

    func body(content: Content) -> some View {
        content.background(MacWindowSheetAnchorView(
            isPresented: $isPresented,
            width: width,
            maxHeight: maxHeight,
            heightRatio: heightRatio,
            sheetContent: sheetContent
        ))
    }
}

private struct MacWindowSheetAnchorView<SheetContent: View>: NSViewRepresentable {
    @Binding var isPresented: Bool
    let width: CGFloat
    let maxHeight: CGFloat
    let heightRatio: CGFloat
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
        coordinator.request = SheetRequest(width: width, maxHeight: maxHeight, heightRatio: heightRatio) { context in
            AnyView(sheetContent(context))
        }
        coordinator.windowDidChange(view.window)
    }

    static func dismantleNSView(_ nsView: AnchorView, coordinator: Coordinator) {
        coordinator.tearDown()
    }

    /// 窗口级 Sheet 的呈现请求
    struct SheetRequest {
        let width: CGFloat
        let maxHeight: CGFloat
        let heightRatio: CGFloat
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
                    width: request.width,
                    maxHeight: request.maxHeight,
                    heightRatio: request.heightRatio,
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

private struct MacSheetBackdropDismissModifier: ViewModifier {
    let isPresented: Binding<Bool>

    func body(content: Content) -> some View {
        content.background(MacSheetBackdropProbe(isPresented: isPresented))
    }
}

private struct MacSheetBackdropProbe: NSViewRepresentable {
    let isPresented: Binding<Bool>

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
        context.coordinator.isPresented = isPresented.wrappedValue
        context.coordinator.dismiss = { isPresented.wrappedValue = false }
        context.coordinator.windowDidChange(view.window)
        context.coordinator.sync()
    }

    static func dismantleNSView(_ nsView: ProbeView, coordinator: Coordinator) {
        coordinator.stop()
    }

    @MainActor
    final class Coordinator {
        weak var window: NSWindow?
        var isPresented = false
        var dismiss: (() -> Void)?
        private var monitor: MacSheetBackdropDismissMonitor?

        func windowDidChange(_ next: NSWindow?) {
            window = next
            sync()
        }

        func sync() {
            guard isPresented, let window else {
                stop()
                return
            }
            guard monitor == nil else { return }
            monitor = MacSheetBackdropDismissMonitor(sheetWindow: window) { [weak self] in
                guard let self else { return }
                self.stop()
                self.isPresented = false
                self.dismiss?()
            }
        }

        func stop() {
            monitor?.stop()
            monitor = nil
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

private struct MacNativeSheetModifier<SheetContent: View>: ViewModifier {
    @Binding var isPresented: Bool
    let idealWidth: CGFloat
    let maxHeight: CGFloat
    let heightRatio: CGFloat
    let sheetContent: (CGSize) -> SheetContent
    @State private var parentSize: CGSize = .zero

    func body(content: Content) -> some View {
        content
            .background(MacWindowSizeProbe(size: $parentSize))
            .sheet(isPresented: $isPresented) {
                let size = MacSheetLayout.constrainedSize(
                    idealWidth: idealWidth,
                    maxHeight: maxHeight,
                    parentSize: parentSize,
                    heightRatio: heightRatio
                )
                sheetContent(size)
                    .frame(width: size.width)
                    .macSheetBackdropDismiss(isPresented: $isPresented)
            }
    }
}

private struct MacWindowSizeProbe: NSViewRepresentable {
    @Binding var size: CGSize

    func makeCoordinator() -> Coordinator {
        Coordinator(size: $size)
    }

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.onWindowChange = { [weak coordinator = context.coordinator] window in
            coordinator?.observe(window)
        }
        return view
    }

    func updateNSView(_ view: ProbeView, context: Context) {
        context.coordinator.observe(view.window)
    }

    @MainActor
    final class Coordinator: NSObject {
        private let size: Binding<CGSize>
        private weak var window: NSWindow?

        init(size: Binding<CGSize>) {
            self.size = size
        }

        func observe(_ next: NSWindow?) {
            guard window !== next else {
                report()
                return
            }
            if let window {
                NotificationCenter.default.removeObserver(self, name: NSWindow.didResizeNotification, object: window)
            }
            window = next
            guard let next else { return }
            NotificationCenter.default.addObserver(self, selector: #selector(windowDidResize), name: NSWindow.didResizeNotification, object: next)
            report()
        }

        @objc private func windowDidResize() {
            report()
        }

        private func report() {
            guard let window else { return }
            let next = MacSheetLayout.parentContentSize(of: window)
            guard size.wrappedValue != next else { return }
            DispatchQueue.main.async { [size] in
                MainActor.assumeIsolated {
                    size.wrappedValue = next
                }
            }
        }

        deinit {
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
