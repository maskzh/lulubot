import SwiftUI

/// 原生按钮菜单（Mac 与 iOS 共用）：标签只有一个图标，点按由系统原生菜单展开
/// （iOS `UIButton.menu` + `showsMenuAsPrimaryAction`，Mac 点击时 `NSMenu.popUp`）。
/// 菜单在展开前按当前状态构建；展开期间不会被 SwiftUI 的更新刷新掉正被按住的项。
public struct NativeMenuButton: View {
    private let icon: MenuIcon
    private let iconSize: CGFloat
    private let hitSize: CGFloat
    private let accessibilityLabel: String
    private let help: String?
    private let isEnabled: Bool
    private let isBordered: Bool
    private let menu: @MainActor () -> MenuModel

    /// - Parameters:
    ///   - iconSize: 图标视觉尺寸
    ///   - hitSize: 点击热区边长（默认与图标同尺寸）
    ///   - isBordered: iOS 使用系统 tinted 圆形按钮外观（等同 SwiftUI `.bordered` + `.circle`），默认纯图标
    ///   - menu: 菜单打开前调用的构建闭包
    public init(
        icon: MenuIcon,
        iconSize: CGFloat,
        hitSize: CGFloat? = nil,
        accessibilityLabel: String,
        help: String? = nil,
        isEnabled: Bool = true,
        isBordered: Bool = false,
        menu: @escaping @MainActor () -> MenuModel
    ) {
        self.icon = icon
        self.iconSize = iconSize
        self.hitSize = hitSize ?? iconSize
        self.accessibilityLabel = accessibilityLabel
        self.help = help
        self.isEnabled = isEnabled
        self.isBordered = isBordered
        self.menu = menu
    }

    public var body: some View {
        #if canImport(UIKit)
        UIKitMenuButton(
            icon: icon,
            iconSize: iconSize,
            accessibilityLabel: accessibilityLabel,
            isEnabled: isEnabled,
            isBordered: isBordered,
            menu: menu
        )
        .frame(width: hitSize, height: hitSize)
        #elseif canImport(AppKit)
        AppKitMenuButton(
            icon: icon,
            iconSize: iconSize,
            accessibilityLabel: accessibilityLabel,
            help: help,
            isEnabled: isEnabled,
            menu: menu
        )
        .frame(width: hitSize, height: hitSize)
        #endif
    }
}

#if canImport(UIKit)
/// iOS 原生菜单按钮：菜单只在创建时设置，打开前由 deferred 元素重新构建
private struct UIKitMenuButton: UIViewRepresentable {
    let icon: MenuIcon
    let iconSize: CGFloat
    let accessibilityLabel: String
    let isEnabled: Bool
    let isBordered: Bool
    let menu: @MainActor () -> MenuModel

    func makeCoordinator() -> Coordinator {
        Coordinator(menu: menu)
    }

    func makeUIView(context: Context) -> UIButton {
        let button: UIButton
        if isBordered {
            // 系统 tinted 按钮 + 胶囊圆角：与 SwiftUI `.bordered` + `.tint(.primary)` 圆形按钮同一套系统外观
            var configuration = UIButton.Configuration.tinted()
            configuration.cornerStyle = .capsule
            configuration.baseForegroundColor = .label
            configuration.baseBackgroundColor = .label
            button = UIButton(configuration: configuration)
        } else {
            button = UIButton(type: .system)
        }
        button.tintColor = .label
        button.showsMenuAsPrimaryAction = true
        button.accessibilityLabel = accessibilityLabel
        context.coordinator.button = button
        applyIcon(to: button, coordinator: context.coordinator)
        button.isEnabled = isEnabled
        button.menu = UIMenu(children: [
            UIDeferredMenuElement.uncached { [weak coordinator = context.coordinator] completion in
                // 菜单打开前重建，保证使用最新状态
                let build: @MainActor () -> [UIMenuElement] = {
                    guard let coordinator else { return [] }
                    return NativeMenuBuilder.uiMenu(coordinator.menu()).children
                }
                if Foundation.Thread.isMainThread {
                    MainActor.assumeIsolated { completion(build()) }
                } else {
                    DispatchQueue.main.async { MainActor.assumeIsolated { completion(build()) } }
                }
            }
        ])
        return button
    }

    /// 严格采用外层 `.frame` 提议的尺寸（系统 tinted 按钮的固有尺寸含内容边距，会撑大圆形）
    func sizeThatFits(_ proposal: ProposedViewSize, uiView _: UIButton, context _: Context) -> CGSize? {
        CGSize(width: proposal.width ?? iconSize, height: proposal.height ?? iconSize)
    }

    func updateUIView(_ button: UIButton, context: Context) {
        // 只更新状态，不重设 menu：重设会刷新正在展开的菜单
        context.coordinator.menu = menu
        if context.coordinator.icon != icon {
            applyIcon(to: button, coordinator: context.coordinator)
        }
        button.isEnabled = isEnabled
        button.accessibilityLabel = accessibilityLabel
    }

    private func applyIcon(to button: UIButton, coordinator: Coordinator? = nil) {
        button.setPreferredSymbolConfiguration(
            UIImage.SymbolConfiguration(pointSize: iconSize),
            forImageIn: .normal
        )
        button.setImage(scaledImage(icon.uiImage(), side: iconSize), for: .normal)
        coordinator?.icon = icon
    }

    /// 资源图片按图标尺寸缩放到等边，系统图标保持自身比例
    private func scaledImage(_ image: UIImage?, side: CGFloat) -> UIImage? {
        guard case .assetImage = icon, let image else { return image }
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = image.scale
        // 品牌图标保留原色，不随按钮着色
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { _ in
            image.draw(in: CGRect(x: 0, y: 0, width: side, height: side))
        }
        .withRenderingMode(.alwaysOriginal)
    }

    /// 持有最新菜单构建闭包；按钮被 UIKit 持有时不额外持有它
    final class Coordinator {
        var menu: @MainActor () -> MenuModel
        weak var button: UIButton?
        /// 当前按钮上显示的图标，变化时才重设图片
        var icon: MenuIcon?

        init(menu: @escaping @MainActor () -> MenuModel) {
            self.menu = menu
        }
    }
}
#elseif canImport(AppKit)
/// Mac 原生菜单按钮：点击时在按钮下方弹出 `NSMenu`
private struct AppKitMenuButton: NSViewRepresentable {
    let icon: MenuIcon
    let iconSize: CGFloat
    let accessibilityLabel: String
    let help: String?
    let isEnabled: Bool
    let menu: @MainActor () -> MenuModel

    func makeNSView(context: Context) -> PopUpMenuButton {
        let button = PopUpMenuButton()
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.imageScaling = .scaleProportionallyDown
        button.focusRingType = .none
        button.contentTintColor = .labelColor
        button.setAccessibilityElement(true)
        button.setAccessibilityRole(.button)
        button.setAccessibilityLabel(accessibilityLabel)
        button.toolTip = help
        button.isEnabled = isEnabled
        button.menuProvider = menu
        button.icon = icon
        button.image = Self.image(for: icon, side: iconSize)
        return button
    }

    func updateNSView(_ button: PopUpMenuButton, context: Context) {
        button.menuProvider = menu
        if button.icon != icon {
            button.icon = icon
            button.image = Self.image(for: icon, side: iconSize)
        }
        button.isEnabled = isEnabled
        button.setAccessibilityLabel(accessibilityLabel)
        button.toolTip = help
    }

    private static func image(for icon: MenuIcon, side: CGFloat) -> NSImage? {
        guard let image = icon.nsImage() else { return nil }
        if case .assetImage = icon {
            image.size = NSSize(width: side, height: side)
        }
        return image
    }
}

/// 点击弹出原生菜单的 NSButton 子类（菜单在点击时构建）
private final class PopUpMenuButton: NSButton {
    var menuProvider: @MainActor () -> MenuModel = { MenuModel(elements: []) }
    /// 当前显示的图标，变化时才重设图片
    var icon: MenuIcon?

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        let model = menuProvider()
        guard !model.isEmpty else { return }
        let menu = NativeMenuBuilder.nsMenu(model)
        let bottom = isFlipped ? bounds.maxY + DS.Popover.anchorSpacing : bounds.minY - DS.Popover.anchorSpacing
        menu.popUp(frameTopLeft: NSPoint(x: bounds.minX, y: bottom), in: self)
    }
}
#endif
