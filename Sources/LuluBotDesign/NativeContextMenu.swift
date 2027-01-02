import SwiftUI

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

extension View {
    /// 右键（Mac）/ 长按（iOS）原生菜单：菜单在打开前按当前状态构建，展开期间不会被 SwiftUI 更新刷新
    /// - Parameter cornerRadius: iOS 长按预览按该圆角裁到元素自身范围；传 nil 时不覆盖系统默认高亮（整行由系统处理）
    /// - Parameter preview: iOS 长按展开后的自定义预览内容（如列表行展开为放大的卡片）；nil 时沿用元素自身快照，Mac 忽略
    public func nativeContextActions(
        cornerRadius: CGFloat? = nil,
        preview: (@MainActor () -> AnyView)? = nil,
        _ model: @escaping @MainActor () -> MenuModel
    ) -> some View {
        modifier(NativeContextMenuModifier(model: model, cornerRadius: cornerRadius, preview: preview))
    }
}

private struct NativeContextMenuModifier: ViewModifier {
    let model: @MainActor () -> MenuModel
    let cornerRadius: CGFloat?
    let preview: (@MainActor () -> AnyView)?

    func body(content: Content) -> some View {
        #if canImport(UIKit)
        // iOS 只在元素下方放一个不参与命中测试的锚点，菜单交互挂在元素所在的 cell 上
        content.background(NativeContextMenuAnchor(provider: model, cornerRadius: cornerRadius, preview: preview))
        #elseif canImport(AppKit)
        // Mac 覆盖层只在右键 / ⌃ 点击时参与命中测试，左键、悬停、滚动照常穿透
        content.overlay(NativeContextMenuOverlay(provider: model))
        #endif
    }
}

/// iOS 长按菜单预览的纯几何与模式判定（抽离为跨平台纯逻辑，便于双端单测覆盖）
public enum NativeContextMenuPreviewGeometry {
    /// 非 cell 宿主（如整屏 ScrollView）长按抬起快照时的外扩留白，避免圆角裁切卡片下方文字
    public static let detachedPreviewPadding: CGFloat = DS.Spacing.md

    /// 是否必须改用脱离宿主的局部快照预览：
    /// 仅 cell 宿主可直接抬起 cell 自身；非 cell 整屏 `_UIHostingView` 若直接抬起会导致整页被隐藏变黑
    public static func usesDetachedSnapshot(isCellHost: Bool) -> Bool {
        !isCellHost
    }

    /// 计算局部快照在容器坐标系下的截取矩形（外扩留白并裁切到容器可视范围内）
    public static func snapshotRect(
        anchorRect: CGRect,
        containerBounds: CGRect,
        padding: CGFloat = detachedPreviewPadding
    ) -> CGRect {
        guard !anchorRect.isEmpty, !containerBounds.isEmpty else { return .zero }
        let expanded = anchorRect.insetBy(dx: -padding, dy: -padding)
        let clipped = expanded.intersection(containerBounds)
        return clipped.isNull ? .zero : clipped
    }
}

#if canImport(UIKit)
private struct NativeContextMenuAnchor: UIViewRepresentable {
    let provider: @MainActor () -> MenuModel
    let cornerRadius: CGFloat?
    let preview: (@MainActor () -> AnyView)?

    func makeCoordinator() -> Coordinator {
        Coordinator(provider: provider, cornerRadius: cornerRadius, preview: preview)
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
        context.coordinator.cornerRadius = cornerRadius
        context.coordinator.preview = preview
        context.coordinator.update(for: view)
    }

    static func dismantleUIView(_: ContextMenuAnchorView, coordinator: Coordinator) {
        coordinator.unregister()
    }

    /// 持有最新构建闭包，并把锚点注册到所在 host 的菜单注册表
    @MainActor
    final class Coordinator {
        var provider: @MainActor () -> MenuModel
        var cornerRadius: CGFloat?
        var preview: (@MainActor () -> AnyView)?
        private weak var registry: NativeContextMenuRegistry?
        private weak var registeredHost: UIView?
        private weak var anchor: UIView?

        init(provider: @escaping @MainActor () -> MenuModel, cornerRadius: CGFloat?, preview: (@MainActor () -> AnyView)?) {
            self.provider = provider
            self.cornerRadius = cornerRadius
            self.preview = preview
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
                depth: NativeContextMenuRegistry.depth(of: view, in: host),
                cornerRadius: cornerRadius,
                preview: { [weak self] in self?.preview?() }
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
        let cornerRadius: CGFloat?
        let preview: @MainActor () -> AnyView?
        let provider: @MainActor () -> MenuModel
    }

    private weak var host: UIView?
    private var entries: [Entry] = []
    private var interaction: UIContextMenuInteraction?
    /// 当前菜单命中的元素，用于把长按预览裁到元素自身而不是整行
    private weak var activeAnchor: UIView?
    private var activeCornerRadius: CGFloat?
    /// 非 cell 宿主（如整屏 ScrollView）长按期间复用的局部卡片快照，保证抬起与回落画面一致
    private var activeSnapshotImage: UIImage?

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

    func register(
        anchor: UIView,
        depth: Int,
        cornerRadius: CGFloat?,
        preview: @escaping @MainActor () -> AnyView?,
        provider: @escaping @MainActor () -> MenuModel
    ) {
        entries.removeAll { $0.anchor == nil || $0.anchor === anchor }
        entries.append(Entry(anchor: anchor, depth: depth, cornerRadius: cornerRadius, preview: preview, provider: provider))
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
        activeAnchor = entry.anchor
        activeCornerRadius = entry.cornerRadius
        activeSnapshotImage = nil
        let preview = entry.preview
        let previewProvider: UIContextMenuContentPreviewProvider? = preview() == nil ? nil : {
            preview().map(Self.previewController)
        }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: previewProvider) { _ in
            NativeMenuBuilder.uiMenu(model)
        }
    }

    func contextMenuInteraction(
        _: UIContextMenuInteraction,
        willEndFor _: UIContextMenuConfiguration,
        animator _: (any UIContextMenuInteractionAnimating)?
    ) {
        activeSnapshotImage = nil
        activeAnchor = nil
        activeCornerRadius = nil
    }

    func contextMenuInteraction(
        _: UIContextMenuInteraction,
        configuration: UIContextMenuConfiguration,
        highlightPreviewForItemWithIdentifier _: any NSCopying
    ) -> UITargetedPreview? {
        targetedPreview()
    }

    func contextMenuInteraction(
        _: UIContextMenuInteraction,
        configuration: UIContextMenuConfiguration,
        dismissalPreviewForItemWithIdentifier _: any NSCopying
    ) -> UITargetedPreview? {
        targetedPreview()
    }

    /// 只把命中的元素（如用户气泡、卡片）作为预览与高亮区域，避免整行 cell 或整屏宿主被抬起；
    /// - cell 宿主：未指定圆角时返回 nil 交给系统默认整行高亮，指定圆角时裁到元素自身
    /// - 非 cell 宿主（如 SwiftUI ScrollView 的整屏 `_UIHostingView`）：绝不能直接把 `host` 传给 `UITargetedPreview`（否则 UIKit 会隐藏整页导致全黑），改为截取命中卡片的局部快照并挂接 `UIPreviewTarget`
    private func targetedPreview() -> UITargetedPreview? {
        guard let host, let anchor = activeAnchor, host.window != nil, anchor.window != nil else { return nil }
        let isCellHost = host is UICollectionViewCell || host is UITableViewCell
        if NativeContextMenuPreviewGeometry.usesDetachedSnapshot(isCellHost: isCellHost) {
            return detachedSnapshotPreview(for: anchor, in: host, cornerRadius: activeCornerRadius)
        }
        guard let radius = activeCornerRadius else { return nil }
        let rect = anchor.convert(anchor.bounds, to: host)
        guard !rect.isEmpty else { return nil }
        let parameters = UIPreviewParameters()
        parameters.backgroundColor = .clear
        parameters.visiblePath = UIBezierPath(roundedRect: rect, cornerRadius: radius)
        return UITargetedPreview(view: host, parameters: parameters)
    }

    /// 针对整屏非 cell 宿主：截取命中卡片及其外扩背景的局部静态图，用独立 `UIImageView` + `UIPreviewTarget` 抬起
    private func detachedSnapshotPreview(for anchor: UIView, in host: UIView, cornerRadius: CGFloat?) -> UITargetedPreview? {
        let container = host.superview ?? host
        let anchorRect = anchor.convert(anchor.bounds, to: container)
        let snapshotRect = NativeContextMenuPreviewGeometry.snapshotRect(
            anchorRect: anchorRect,
            containerBounds: container.bounds
        )
        guard !snapshotRect.isEmpty else { return nil }

        let image: UIImage
        if let cached = activeSnapshotImage {
            image = cached
        } else {
            let renderer = UIGraphicsImageRenderer(size: snapshotRect.size)
            let rendered = renderer.image { _ in
                container.drawHierarchy(
                    in: CGRect(
                        x: -snapshotRect.minX,
                        y: -snapshotRect.minY,
                        width: container.bounds.width,
                        height: container.bounds.height
                    ),
                    afterScreenUpdates: false
                )
            }
            activeSnapshotImage = rendered
            image = rendered
        }

        let previewView = UIImageView(image: image)
        previewView.frame = CGRect(origin: .zero, size: snapshotRect.size)
        let parameters = UIPreviewParameters()
        parameters.backgroundColor = .clear
        let radius = cornerRadius ?? DS.Radius.xl
        parameters.visiblePath = UIBezierPath(roundedRect: previewView.bounds, cornerRadius: radius)
        let centerInHost = container.convert(CGPoint(x: snapshotRect.midX, y: snapshotRect.midY), to: host)
        let target = UIPreviewTarget(container: host, center: centerInHost)
        return UITargetedPreview(view: previewView, parameters: parameters, target: target)
    }

    /// 长按展开的自定义预览：SwiftUI 内容承载在透明宿主里，按内容自适应尺寸
    private static func previewController(_ content: AnyView) -> UIViewController {
        let controller = UIHostingController(rootView: content)
        controller.view.backgroundColor = .clear
        controller.preferredContentSize = controller.sizeThatFits(
            in: CGSize(width: DS.Layout.contextPreviewWidth, height: .greatestFiniteMagnitude)
        )
        return controller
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
