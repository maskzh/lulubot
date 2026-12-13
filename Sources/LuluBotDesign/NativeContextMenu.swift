import SwiftUI

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

extension View {
    /// 右键（Mac）/ 长按（iOS）原生菜单：菜单在打开前按当前状态构建，展开期间不会被 SwiftUI 更新刷新
    public func nativeContextActions(_ model: @escaping @MainActor () -> MenuModel) -> some View {
        modifier(NativeContextMenuModifier(model: model))
    }
}

private struct NativeContextMenuModifier: ViewModifier {
    let model: @MainActor () -> MenuModel

    func body(content: Content) -> some View {
        #if canImport(UIKit)
        // iOS 只在元素下方放一个不参与命中测试的锚点，菜单交互挂在元素所在的 cell 上
        content.background(NativeContextMenuAnchor(provider: model))
        #elseif canImport(AppKit)
        // Mac 覆盖层只在右键 / ⌃ 点击时参与命中测试，左键、悬停、滚动照常穿透
        content.overlay(NativeContextMenuOverlay(provider: model))
        #endif
    }
}

#if canImport(UIKit)
private struct NativeContextMenuAnchor: UIViewRepresentable {
    let provider: @MainActor () -> MenuModel

    func makeCoordinator() -> Coordinator {
        Coordinator(provider: provider)
    }

    func makeUIView(context: Context) -> ContextMenuAnchorView {
        let view = ContextMenuAnchorView()
        // 只作为区域与注册锚点，不参与命中测试：点按、滚动、文本选择照常交给内容
        view.isUserInteractionEnabled = false
        view.onWindowChange = { [weak coordinator = context.coordinator, weak view] in
            guard let view else { return }
            coordinator?.update(for: view)
        }
        return view
    }

    func updateUIView(_ view: ContextMenuAnchorView, context: Context) {
        context.coordinator.provider = provider
        context.coordinator.update(for: view)
    }

    static func dismantleUIView(_: ContextMenuAnchorView, coordinator: Coordinator) {
        coordinator.unregister()
    }

    /// 持有最新构建闭包，并把锚点注册到所在 host 的菜单注册表
    @MainActor
    final class Coordinator {
        var provider: @MainActor () -> MenuModel
        private weak var registry: NativeContextMenuRegistry?
        private weak var registeredHost: UIView?
        private weak var anchor: UIView?

        init(provider: @escaping @MainActor () -> MenuModel) {
            self.provider = provider
        }

        /// 锚点换窗口或换 host（cell 复用）时重新注册
        func update(for view: UIView) {
            guard view.window != nil, let host = NativeContextMenuRegistry.hostView(startingAt: view) else {
                unregister()
                return
            }
            guard registry == nil || registeredHost !== host else { return }
            unregister()
            let registry = NativeContextMenuRegistry.registry(for: host)
            registry.register(
                anchor: view,
                depth: NativeContextMenuRegistry.depth(of: view, in: host)
            ) { [weak self] in
                self?.provider() ?? MenuModel(elements: [])
            }
            self.registry = registry
            registeredHost = host
            anchor = view
        }

        func unregister() {
            registry?.unregister(anchor: anchor)
            registry = nil
            registeredHost = nil
            anchor = nil
        }
    }
}

private final class ContextMenuAnchorView: UIView {
    var onWindowChange: (() -> Void)?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        onWindowChange?()
    }
}

/// 每个 host（cell 或 SwiftUI hosting view）挂一个 `UIContextMenuInteraction`，长按时按触点查找已注册的元素。
/// 交互挂在 host 上而不是铺覆盖层，因此不挡点按、滚动与文本选择。
@MainActor
final class NativeContextMenuRegistry: NSObject, UIContextMenuInteractionDelegate {
    private struct Entry {
        weak var anchor: UIView?
        let depth: Int
        let provider: @MainActor () -> MenuModel
    }

    private weak var host: UIView?
    private var entries: [Entry] = []
    private var interaction: UIContextMenuInteraction?

    static func registry(for host: UIView) -> NativeContextMenuRegistry {
        if let existing = objc_getAssociatedObject(host, &nativeContextActionsRegistryKey) as? NativeContextMenuRegistry {
            return existing
        }
        let registry = NativeContextMenuRegistry(host: host)
        objc_setAssociatedObject(host, &nativeContextActionsRegistryKey, registry, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return registry
    }

    private init(host: UIView) {
        self.host = host
        super.init()
        let interaction = UIContextMenuInteraction(delegate: self)
        host.addInteraction(interaction)
        self.interaction = interaction
    }

    func register(anchor: UIView, depth: Int, provider: @escaping @MainActor () -> MenuModel) {
        entries.removeAll { $0.anchor == nil }
        entries.append(Entry(anchor: anchor, depth: depth, provider: provider))
    }

    func unregister(anchor: UIView?) {
        guard let anchor else { return }
        entries.removeAll { $0.anchor === anchor }
    }

    func contextMenuInteraction(
        _: UIContextMenuInteraction,
        configurationForMenuAtLocation location: CGPoint
    ) -> UIContextMenuConfiguration? {
        guard let host, let entry = entry(at: location, in: host) else { return nil }
        let model = entry.provider()
        guard !model.isEmpty else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in
            NativeMenuBuilder.uiMenu(model)
        }
    }

    /// 触点所在的最内层元素（层级最深优先，其次面积更小者）
    private func entry(at location: CGPoint, in host: UIView) -> Entry? {
        var best: (entry: Entry, area: CGFloat)?
        for entry in entries {
            guard let anchor = entry.anchor, anchor.window != nil else { continue }
            let rect = anchor.convert(anchor.bounds, to: host)
            guard rect.contains(location) else { continue }
            let area = rect.width * rect.height
            guard let current = best else {
                best = (entry, area)
                continue
            }
            if entry.depth > current.entry.depth || (entry.depth == current.entry.depth && area < current.area) {
                best = (entry, area)
            }
        }
        return best?.entry
    }

    /// 元素所在的 host：优先 cell，其次 SwiftUI hosting view
    static func hostView(startingAt view: UIView) -> UIView? {
        var candidate = view.superview
        var hostingView: UIView?
        while let current = candidate {
            if current is UICollectionViewCell || current is UITableViewCell {
                return current
            }
            if String(describing: type(of: current)).contains("HostingView") {
                hostingView = current
            }
            candidate = current.superview
        }
        return hostingView ?? view.superview
    }

    /// 视图在 host 层级里的深度（越深越靠内）
    static func depth(of view: UIView, in host: UIView) -> Int {
        var depth = 0
        var candidate: UIView? = view
        while let current = candidate, current !== host {
            depth += 1
            candidate = current.superview
        }
        return depth
    }
}

/// 关联对象键：UIKit 只把地址当键，不读取值
nonisolated(unsafe) private var nativeContextActionsRegistryKey: UInt8 = 0
#elseif canImport(AppKit)
private struct NativeContextMenuOverlay: NSViewRepresentable {
    let provider: @MainActor () -> MenuModel

    func makeNSView(context: Context) -> ContextMenuView {
        let view = ContextMenuView()
        view.provider = provider
        return view
    }

    func updateNSView(_ view: ContextMenuView, context: Context) {
        view.provider = provider
    }
}

/// 只做右键菜单的透明覆盖视图：除右键与 ⌃ 点击外一律不参与命中测试
private final class ContextMenuView: NSView {
    var provider: @MainActor () -> MenuModel = { MenuModel(elements: []) }

    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let event = NSApp.currentEvent else { return nil }
        switch event.type {
        case .rightMouseDown:
            return super.hitTest(point)
        case .leftMouseDown where event.modifierFlags.contains(.control):
            return super.hitTest(point)
        default:
            return nil
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let model = provider()
        guard !model.isEmpty else { return nil }
        return NativeMenuBuilder.nsMenu(model)
    }

    override func rightMouseDown(with event: NSEvent) {
        guard let menu = menu(for: event) else { return }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    override func mouseDown(with event: NSEvent) {
        guard event.modifierFlags.contains(.control), let menu = menu(for: event) else {
            super.mouseDown(with: event)
            return
        }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }
}
#endif
