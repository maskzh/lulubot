import LuluBotClient
import LuluBotCore
import SwiftUI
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
        UIMenu(title: model.title ?? "", children: uiElements(model.elements, remoteFiles: model.remoteFiles))
    }

    private static func uiElements(_ elements: [MenuElement], remoteFiles: RemoteFiles?) -> [UIMenuElement] {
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
                let items = uiElements(children, remoteFiles: remoteFiles)
                if !items.isEmpty {
                    segments.append((title, items))
                }
            case .action(let action):
                current.append(uiAction(action, remoteFiles: remoteFiles))
            case .submenu(let title, let icon, let children, let subtitle):
                current.append(UIMenu(
                    title: title,
                    subtitle: subtitle,
                    image: icon?.uiImage(remoteFiles: remoteFiles),
                    children: uiElements(children, remoteFiles: remoteFiles)
                ))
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

    private static func uiAction(_ action: MenuAction, remoteFiles: RemoteFiles?) -> UIAction {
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
            image: action.icon?.uiImage(remoteFiles: remoteFiles),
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
        populate(model, into: menu)
        return menu
    }

    /// 把菜单模型填充进已存在的原生菜单（供 `NSMenuDelegate.menuNeedsUpdate` 动态重建菜单项）
    public static func populate(_ model: MenuModel, into menu: NSMenu)
    {
        // 状态由模型决定，不让 AppKit 按响应链自动启用 / 禁用
        menu.autoenablesItems = false
        append(model.elements, to: menu, remoteFiles: model.remoteFiles)
    }

    private static func append(_ elements: [MenuElement], to menu: NSMenu, remoteFiles: RemoteFiles?) {
        for element in elements {
            switch element.content {
            case .separator:
                menu.addItem(.separator())
            case .group(let title, let children):
                if let title {
                    menu.addItem(.sectionHeader(title: title))
                }
                append(children, to: menu, remoteFiles: remoteFiles)
            case .submenu(let title, let icon, let children, let subtitle):
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                item.subtitle = subtitle
                setImage(icon, on: item, remoteFiles: remoteFiles)
                let submenu = NSMenu(title: title)
                submenu.autoenablesItems = false
                append(children, to: submenu, remoteFiles: remoteFiles)
                item.submenu = submenu
                menu.addItem(item)
            case .action(let action):
                let box = MenuActionBox(action.handler)
                let item = NSMenuItem(title: action.title, action: #selector(MenuActionBox.run), keyEquivalent: action.keyEquivalent ?? "")
                item.target = box
                // target 不持有对象，用 representedObject 保住闭包
                item.representedObject = box
                setImage(
                    action.icon,
                    on: item,
                    tint: action.role == .destructive ? .systemRed : nil,
                    remoteFiles: remoteFiles
                )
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
    private static func setImage(_ icon: MenuIcon?, on item: NSMenuItem, tint: NSColor? = nil, remoteFiles: RemoteFiles?) {
        guard var image = icon?.nsImage(remoteFiles: remoteFiles) else { return }
        if let tint, image.isTemplate, let tinted = image.withSymbolConfiguration(.init(paletteColors: [tint])) {
            tinted.isTemplate = false
            image = tinted
        }
        item.image = image
        item.alwaysShowImage()
    }
    #endif

    /// 头像画布边长：头像直径外预留安全留白，普通成员与 Lead 同画布保证圆心与直径严格一致
    private static var avatarCanvasSide: CGFloat {
        DS.Avatar.menuSide + DS.Avatar.menuCanvasInset * 2
    }

    /// 成员头像内容：复用唯一真源 `BotAvatarView`，Lead 在右下角叠加金黄色星标徽标
    private static func avatarContent(bot: Bot, isLead: Bool, remoteFiles: RemoteFiles?) -> some View {
        let side = DS.Avatar.menuSide
        let image = loadedAvatarImage(for: bot, remoteFiles: remoteFiles)
        let avatar = BotAvatarView(bot: bot, size: side, image: image)
        return Group {
            if isLead {
                avatar.botStatusBadge(state: .idle, avatarSize: side, isLead: true)
            } else {
                avatar
            }
        }
        .padding(DS.Avatar.menuCanvasInset)
        .frame(width: avatarCanvasSide, height: avatarCanvasSide)
    }

    /// 菜单头像解码倍率（覆盖 iOS 最高 3x 屏，菜单位图渲染倍率不超过它）
    private static let menuAvatarDecodeScale: CGFloat = 3

    /// 自定义头像路径优先按连接隔离的 RemoteFiles 加载，未命中再回退单服兼容入口
    private static func loadedAvatarImage(for bot: Bot, remoteFiles: RemoteFiles?) -> Image? {
        guard let path = bot.avatar, path.hasPrefix("/") else { return nil }
        let pixels = BotAvatarImages.maxPixelSize(forPointSize: DS.Avatar.menuSide, scale: menuAvatarDecodeScale)
        return remoteFiles.flatMap { BotAvatarImages.loadForFiles?(path, $0, pixels) } ?? BotAvatarImages.load?(path, pixels)
    }

    #if canImport(UIKit)
    /// 渲染头像位图：注入当前实时深浅色与至少 2x 缩放，固定原色渲染不随菜单着色
    fileprivate static func avatarImage(bot: Bot, isLead: Bool, remoteFiles: RemoteFiles?) -> UIImage? {
        let traits = UITraitCollection.current
        let content = avatarContent(bot: bot, isLead: isLead, remoteFiles: remoteFiles)
            .environment(\.colorScheme, traits.userInterfaceStyle == .dark ? .dark : .light)
        let renderer = ImageRenderer(content: content)
        renderer.scale = max(traits.displayScale, 2)
        return renderer.uiImage?.withRenderingMode(.alwaysOriginal)
    }
    #elseif canImport(AppKit)
    /// 渲染头像位图：注入当前实时深浅色与至少 2x 缩放，逻辑尺寸为画布点数，原色且模板属性为 false
    fileprivate static func avatarImage(bot: Bot, isLead: Bool, remoteFiles: RemoteFiles?) -> NSImage? {
        let isDark = NSApp?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let content = avatarContent(bot: bot, isLead: isLead, remoteFiles: remoteFiles)
            .environment(\.colorScheme, isDark ? .dark : .light)
        let renderer = ImageRenderer(content: content)
        renderer.scale = max(NSScreen.main?.backingScaleFactor ?? 2, 2)
        guard let cgImage = renderer.cgImage else { return nil }
        let side = avatarCanvasSide
        let image = NSImage(cgImage: cgImage, size: NSSize(width: side, height: side))
        image.isTemplate = false
        return image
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

#if canImport(UIKit)
extension MenuIcon {
    /// 映射成 UIKit 图片：品牌资源保留原色，系统图标默认跟随按钮前景，Bot 头像按原色渲染位图
    @MainActor
    func uiImage(remoteFiles: RemoteFiles? = nil) -> UIImage? {
        switch self {
        case .systemImage(let name):
            return UIImage(systemName: name)
        case .assetImage(let name):
            return UIImage(named: name)?.withRenderingMode(.alwaysOriginal)
        case .botAvatar(let bot, let isLead):
            return NativeMenuBuilder.avatarImage(bot: bot, isLead: isLead, remoteFiles: remoteFiles)
        }
    }
}
#elseif canImport(AppKit)
extension MenuIcon {
    /// 菜单图标统一占用的方框边长（pt），与菜单正文字号相称
    private static let menuImageSide: CGFloat = 16
    /// 系统图标的符号字号（pt），与菜单正文一致
    private static let menuSymbolPointSize: CGFloat = 13

    /// 映射成 AppKit 图片：品牌资源保留原色，系统图标作为模板图；尺寸统一，避免各图标原始尺寸不一；Bot 头像按原色渲染位图
    @MainActor
    func nsImage(remoteFiles: RemoteFiles? = nil) -> NSImage? {
        switch self {
        case .systemImage(let name):
            let config = NSImage.SymbolConfiguration(pointSize: Self.menuSymbolPointSize, weight: .regular)
            let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(config)
            image?.isTemplate = true
            return image
        case .assetImage(let name):
            guard let source = NSImage(named: name), source.size.width > 0, source.size.height > 0 else { return nil }
            // 按比例缩进统一方框，不改动共享的原图
            let image = source.copy() as! NSImage
            let scale = Self.menuImageSide / max(source.size.width, source.size.height)
            image.size = NSSize(width: source.size.width * scale, height: source.size.height * scale)
            image.isTemplate = false
            return image
        case .botAvatar(let bot, let isLead):
            return NativeMenuBuilder.avatarImage(bot: bot, isLead: isLead, remoteFiles: remoteFiles)
        }
    }
}

extension NSMenuItem {
    /// macOS 27 `NSMenuItem.preferredImageVisibility` 的 KVC 键名
    private static let preferredImageVisibilityKey = "preferredImageVisibility"
    /// macOS 27 `NSMenuItem.preferredImageVisibility` 的 setter 选择子
    private static let preferredImageVisibilitySetter = NSSelectorFromString("setPreferredImageVisibility:")
    /// `NSMenuItem.ImageVisibility.visible` 枚举原始值（动态设置，兼容 macOS 26 SDK 编译）
    private static let visibleImageVisibilityRawValue = 1

    /// macOS 27 起菜单项图片默认隐藏，显式要求始终显示；macOS 26 SDK 编译时不直接引用 macOS 27 符号
    func alwaysShowImage() {
        if #available(macOS 27.0, *), responds(to: Self.preferredImageVisibilitySetter) {
            setValue(Self.visibleImageVisibilityRawValue, forKey: Self.preferredImageVisibilityKey)
        }
    }
}
#endif
