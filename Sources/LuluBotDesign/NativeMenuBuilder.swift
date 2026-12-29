#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// 把共享菜单模型渲染成各端原生菜单（iOS `UIMenu` / Mac `NSMenu`）
@MainActor
public enum NativeMenuBuilder {
    #if canImport(UIKit)
    /// 构建 iOS 原生菜单；分隔线与分组渲染成 iOS 菜单的组间分隔线
    public static func uiMenu(_ model: MenuModel) -> UIMenu
    {
        UIMenu(title: model.title ?? "", children: uiElements(model.elements))
    }

    private static func uiElements(_ elements: [MenuElement]) -> [UIMenuElement] {
        // 按分隔线 / 分组切段：iOS 菜单没有分隔元素，只能用内联子菜单的边界画分隔线
        var segments: [(title: String?, items: [UIMenuElement])] = []
        var current: [UIMenuElement] = []
        var currentTitle: String?

        func flush() {
            guard !current.isEmpty else {
                currentTitle = nil
                return
            }
            segments.append((currentTitle, current))
            current = []
            currentTitle = nil
        }

        for element in elements {
            switch element.content {
            case .separator:
                flush()
            case .group(let title, let children):
                flush()
                let items = uiElements(children)
                if !items.isEmpty {
                    segments.append((title, items))
                }
            case .action(let action):
                current.append(uiAction(action))
            case .submenu(let title, let icon, let children):
                current.append(UIMenu(title: title, image: icon?.uiImage, children: uiElements(children)))
            }
        }
        flush()

        guard segments.count > 1 else {
            return segments.first?.items ?? []
        }
        // 单一分段不包内联菜单，避免多出一层没有意义的容器
        return segments.map { segment in
            UIMenu(title: segment.title ?? "", options: .displayInline, children: segment.items)
        }
    }

    private static func uiAction(_ action: MenuAction) -> UIAction {
        var attributes: UIMenuElement.Attributes = []
        if !action.isEnabled {
            attributes.insert(.disabled)
        }
        if action.role == .destructive {
            attributes.insert(.destructive)
        }
        return UIAction(
            title: action.title,
            subtitle: action.subtitle,
            image: action.icon?.uiImage,
            identifier: nil,
            discoverabilityTitle: nil,
            attributes: attributes,
            state: action.isChecked ? .on : .off
        ) { _ in
            action.handler()
        }
    }
    #elseif canImport(AppKit)
    /// 构建 Mac 原生菜单
    public static func nsMenu(_ model: MenuModel) -> NSMenu
    {
        let menu = NSMenu(title: model.title ?? "")
        // 状态由模型决定，不让 AppKit 按响应链自动启用 / 禁用
        menu.autoenablesItems = false
        append(model.elements, to: menu)
        return menu
    }

    private static func append(_ elements: [MenuElement], to menu: NSMenu) {
        for element in elements {
            switch element.content {
            case .separator:
                menu.addItem(.separator())
            case .group(let title, let children):
                if let title {
                    menu.addItem(.sectionHeader(title: title))
                }
                append(children, to: menu)
            case .submenu(let title, let icon, let children):
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                setImage(icon, on: item)
                let submenu = NSMenu(title: title)
                submenu.autoenablesItems = false
                append(children, to: submenu)
                item.submenu = submenu
                menu.addItem(item)
            case .action(let action):
                let box = MenuActionBox(action.handler)
                let item = NSMenuItem(title: action.title, action: #selector(MenuActionBox.run), keyEquivalent: action.keyEquivalent ?? "")
                item.target = box
                // target 不持有对象，用 representedObject 保住闭包
                item.representedObject = box
                setImage(action.icon, on: item, tint: action.role == .destructive ? .systemRed : nil)
                item.isEnabled = action.isEnabled
                item.state = action.isChecked ? .on : .off
                item.subtitle = action.subtitle
                if action.keyEquivalent != nil {
                    item.keyEquivalentModifierMask = action.keyEquivalentModifiers.nsFlags
                }
                if action.role == .destructive {
                    item.attributedTitle = NSAttributedString(
                        string: action.title,
                        attributes: [.foregroundColor: NSColor.systemRed]
                    )
                }
                menu.addItem(item)
            }
        }
    }

    /// macOS 27 起 AppKit 默认隐藏菜单项图片，模型里给了图标就要求始终显示；
    /// tint 用于删除类菜单项：系统符号图标与红色标题同色（模板图会被菜单染成文字色）
    private static func setImage(_ icon: MenuIcon?, on item: NSMenuItem, tint: NSColor? = nil) {
        guard var image = icon?.nsImage else { return }
        if let tint, image.isTemplate, let tinted = image.withSymbolConfiguration(.init(paletteColors: [tint])) {
            tinted.isTemplate = false
            image = tinted
        }
        item.image = image
        if #available(macOS 27.0, *) {
            item.preferredImageVisibility = .visible
        }
    }
    #endif
}

#if canImport(AppKit)
/// 菜单项动作载体：`NSMenuItem.target` 不持有对象，`representedObject` 同时强持有它
@MainActor
private final class MenuActionBox: NSObject {
    private let handler: @MainActor () -> Void

    init(_ handler: @escaping @MainActor () -> Void) {
        self.handler = handler
    }

    @objc func run() {
        // 等菜单跟踪结束、弹出调用返回后再执行：动作里可能隐藏窗口或弹出新窗口，不能和菜单收起的布局交织
        let handler = handler
        DispatchQueue.main.async { handler() }
    }
}

extension NSMenu {
    /// `popUp(positioning: nil, at:in:)` 的定位点是首项顶边，菜单窗口外框比它高出这段内边距（macOS 27 实测 5pt）
    private static let windowTopInset: CGFloat = 5

    /// 按菜单窗口外框定位弹出：`frameTopLeft` 是外框左上角在 `view` 坐标系中的位置
    public func popUp(frameTopLeft point: NSPoint, in view: NSView) {
        let dy = view.isFlipped ? Self.windowTopInset : -Self.windowTopInset
        popUp(positioning: nil, at: NSPoint(x: point.x, y: point.y + dy), in: view)
    }
}

extension MenuKeyModifiers {
    /// 映射成 AppKit 的快捷键修饰键
    var nsFlags: NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if contains(.command) { flags.insert(.command) }
        if contains(.option) { flags.insert(.option) }
        if contains(.control) { flags.insert(.control) }
        if contains(.shift) { flags.insert(.shift) }
        return flags
    }
}
#endif

extension MenuIconTint {
    /// Lead 金星 sRGB 分量（与 StatusBadge 星标金黄渐变下缘一致，双端共用）
    fileprivate static let leadGoldComponents: (red: CGFloat, green: CGFloat, blue: CGFloat) = (1.0, 0.68, 0.0)
}

#if canImport(UIKit)
extension MenuIcon {
    /// 映射成 UIKit 图片：品牌资源保留原色，系统图标默认跟随按钮前景，带语义着色时固定原色渲染
    var uiImage: UIImage? {
        switch self {
        case .systemImage(let name, let tint):
            let image = UIImage(systemName: name)
            guard let tint else { return image }
            return image?.withTintColor(tint.uiColor, renderingMode: .alwaysOriginal)
        case .assetImage(let name):
            return UIImage(named: name)?.withRenderingMode(.alwaysOriginal)
        }
    }
}

extension MenuIconTint {
    /// 着色对应的 UIKit 颜色
    var uiColor: UIColor {
        switch self {
        case .leadGold:
            return UIColor(red: Self.leadGoldComponents.red, green: Self.leadGoldComponents.green, blue: Self.leadGoldComponents.blue, alpha: 1)
        }
    }
}
#elseif canImport(AppKit)
extension MenuIcon {
    /// 菜单图标统一占用的方框边长（pt），与菜单正文字号相称
    private static let menuImageSide: CGFloat = 16
    /// 系统图标的符号字号（pt），与菜单正文一致
    private static let menuSymbolPointSize: CGFloat = 13

    /// 映射成 AppKit 图片：品牌资源保留原色，系统图标作为模板图（带语义着色时固定原色）；尺寸统一，避免各图标原始尺寸不一
    var nsImage: NSImage? {
        switch self {
        case .systemImage(let name, let tint):
            let base = NSImage.SymbolConfiguration(pointSize: Self.menuSymbolPointSize, weight: .regular)
            let config = tint.map { NSImage.SymbolConfiguration(paletteColors: [$0.nsColor]).applying(base) } ?? base
            let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(config)
            image?.isTemplate = tint == nil
            return image
        case .assetImage(let name):
            guard let source = NSImage(named: name), source.size.width > 0, source.size.height > 0 else { return nil }
            // 按比例缩进统一方框，不改动共享的原图
            let image = source.copy() as! NSImage
            let scale = Self.menuImageSide / max(source.size.width, source.size.height)
            image.size = NSSize(width: source.size.width * scale, height: source.size.height * scale)
            image.isTemplate = false
            return image
        }
    }
}

extension MenuIconTint {
    /// 着色对应的 AppKit 颜色
    var nsColor: NSColor {
        switch self {
        case .leadGold:
            return NSColor(srgbRed: Self.leadGoldComponents.red, green: Self.leadGoldComponents.green, blue: Self.leadGoldComponents.blue, alpha: 1)
        }
    }
}
#endif
