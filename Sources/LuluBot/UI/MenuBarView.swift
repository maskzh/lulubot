import AppKit
import Carbon
import LuluBotCore
import Observation
import LuluBotDesign
import SwiftUI

/// 菜单栏原生菜单图标缓存（将 SwiftUI BotAvatar、应用图标与系统符号渲染为 16×16pt @2x NSImage，确保 NSMenuItem 原生展示）
@MainActor
private enum MenuBarItemIconCache {
    private static let iconSize: CGFloat = 16
    private static var botAvatarCache: [String: NSImage] = [:]
    private static var symbolCache: [String: NSImage] = [:]
    private static var cachedAppIcon: NSImage?

    static var appIcon: NSImage {
        if let cachedAppIcon { return cachedAppIcon }
        let src = NSApp.applicationIconImage ?? NSImage(named: NSImage.applicationIconName) ?? NSImage()
        // AppIcon.icns 自带 macOS 规范外留白，轻微放大使圆角本体与 16pt 圆形 Bot 头像视觉等大
        let rendered = render(size: iconSize) {
            src.draw(in: NSRect(x: -1.5, y: -1.5, width: iconSize + 3, height: iconSize + 3))
        }
        rendered.isTemplate = false
        cachedAppIcon = rendered
        return rendered
    }

    static func symbol(_ name: String) -> NSImage? {
        if let cached = symbolCache[name] { return cached }
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
        guard let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(config) else {
            return nil
        }
        img.isTemplate = true
        symbolCache[name] = img
        return img
    }

    static func botAvatar(for bot: Bot) -> NSImage {
        let key = "\(bot.id)|\(bot.name)|\(bot.avatar ?? "")"
        if let cached = botAvatarCache[key] { return cached }
        if botAvatarCache.count > 64 { botAvatarCache.removeAll(keepingCapacity: true) }

        let renderer = ImageRenderer(content: BotAvatar(bot: bot, size: iconSize, overflows: false))
        renderer.scale = 2.0
        if let cgImage = renderer.cgImage {
            let img = NSImage(cgImage: cgImage, size: NSSize(width: iconSize, height: iconSize))
            img.isTemplate = false
            botAvatarCache[key] = img
            return img
        }
        return appIcon
    }

    private static func render(size: CGFloat, draw: () -> Void) -> NSImage {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(size * 2),
            pixelsHigh: Int(size * 2),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )!
        rep.size = NSSize(width: size, height: size)
        NSGraphicsContext.saveGraphicsState()
        let ctx = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current = ctx
        ctx?.imageInterpolation = .high
        draw()
        NSGraphicsContext.restoreGraphicsState()
        let img = NSImage(size: NSSize(width: size, height: size))
        img.addRepresentation(rep)
        return img
    }
}

/// 原生 AppKit 菜单栏控制器（替代 SwiftUI MenuBarExtra）：
/// 直接由 macOS WindowServer 管理 NSStatusItem 与 NSMenu，在全屏 Space 与 .regular / .accessory 策略切换下均可稳定显示并展开
@MainActor
final class StatusBarController: NSObject, NSMenuDelegate {
    private let state: AppState
    private let onOpenChat: () -> Void
    private let onOpenBotChat: (Bot) -> Void
    private let onOpenSettings: () -> Void
    /// 彻底退出（连同 herdr-core 中的 Bot）
    private let onQuit: () -> Void

    private let statusItem: NSStatusItem
    private let menu = NSMenu()
    private var menuBots: [Bot] = []

    init(
        state: AppState,
        onOpenChat: @escaping () -> Void,
        onOpenBotChat: @escaping (Bot) -> Void,
        onOpenSettings: @escaping () -> Void,
        onQuit: @escaping () -> Void
    ) {
        self.state = state
        self.onOpenChat = onOpenChat
        self.onOpenBotChat = onOpenBotChat
        self.onOpenSettings = onOpenSettings
        self.onQuit = onQuit
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()

        menu.delegate = self
        // 不静态绑定 statusItem.menu，改由按钮点击时直接 popUp，避免 .regular 策略下全屏 Space 拦截系统菜单栏追踪
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(handleStatusButtonClick(_:))
            button.sendAction(on: [.leftMouseDown, .rightMouseDown])
        }
        observeIconState()
        // 预热 Bot 头像缓存，避免全屏自动隐藏菜单栏点击瞬间同步渲染卡顿
        for bot in state.bots {
            _ = MenuBarItemIconCache.botAvatar(for: bot)
        }
    }

    @objc private func handleStatusButtonClick(_ sender: NSStatusBarButton) {
        menuNeedsUpdate(menu)
        let origin = NSPoint(x: 0, y: sender.bounds.height + 4)
        menu.popUp(positioning: nil, at: origin, in: sender)
    }

    private func observeIconState() {
        withObservationTracking {
            let icon = state.activeTaskCount > 0 ? MenuBarIcon.active : MenuBarIcon.idle
            statusItem.button?.image = icon
            statusItem.button?.imagePosition = .imageOnly
            statusItem.button?.setAccessibilityTitle(L10n.appName)
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeIconState() }
        }
    }

    // MARK: - NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        menuBots = state.bots

        let openItem = NSMenuItem(
            title: L("打开 \(L10n.appName)", "Open \(L10n.appName)"),
            action: #selector(handleOpenChat),
            keyEquivalent: ""
        )
        openItem.target = self
        openItem.apply(hotKey: state.quickEntryHotKey)
        menu.addItem(openItem)

        if !menuBots.isEmpty {
            menu.addItem(.separator())
            for (index, bot) in menuBots.enumerated() {
                let item = NSMenuItem(
                    title: bot.name,
                    action: #selector(handleOpenBot(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.tag = index
                item.image = MenuBarItemIconCache.botAvatar(for: bot)
                item.apply(hotKey: bot.hotKey)
                menu.addItem(item)
            }
        }

        menu.addItem(.separator())

        let settingsItem = NSMenuItem(
            title: L("设置", "Settings"),
            action: #selector(handleOpenSettings),
            keyEquivalent: ","
        )
        settingsItem.keyEquivalentModifierMask = [.command]
        settingsItem.target = self
        settingsItem.image = MenuBarItemIconCache.symbol("gearshape")
        menu.addItem(settingsItem)

        let quitItem = NSMenuItem(
            title: L("退出 \(L10n.appName)", "Quit \(L10n.appName)"),
            action: #selector(handleQuit),
            keyEquivalent: "q"
        )
        quitItem.keyEquivalentModifierMask = [.command]
        quitItem.target = self
        quitItem.image = MenuBarItemIconCache.symbol("power")
        menu.addItem(quitItem)
    }

    @objc private func handleOpenChat() {
        onOpenChat()
    }

    @objc private func handleOpenBot(_ sender: NSMenuItem) {
        guard menuBots.indices.contains(sender.tag) else { return }
        onOpenBotChat(menuBots[sender.tag])
    }

    @objc private func handleOpenSettings() {
        onOpenSettings()
    }

    @objc private func handleQuit() {
        onQuit()
    }
}

private extension NSMenuItem {
    /// 将 Carbon 全局快捷键映射为 NSMenuItem 右对齐快捷键展示（如 ⌥Space、⌥1、⇧⌘A）
    func apply(hotKey: HotKeyCombo?) {
        guard let hotKey, let key = hotKey.menuKeyEquivalent else { return }
        keyEquivalent = key
        var mods: NSEvent.ModifierFlags = []
        if hotKey.modifiers & UInt32(cmdKey) != 0 { mods.insert(.command) }
        if hotKey.modifiers & UInt32(optionKey) != 0 { mods.insert(.option) }
        if hotKey.modifiers & UInt32(controlKey) != 0 { mods.insert(.control) }
        if hotKey.modifiers & UInt32(shiftKey) != 0 { mods.insert(.shift) }
        keyEquivalentModifierMask = mods
    }
}

private extension HotKeyCombo {
    var menuKeyEquivalent: String? {
        switch Int(keyCode) {
        case kVK_Space: return " "
        case kVK_Return: return "\r"
        case kVK_Tab: return "\t"
        case kVK_Delete: return "\u{0008}"
        case kVK_ForwardDelete: return "\u{007F}"
        case kVK_LeftArrow: return String(UnicodeScalar(NSLeftArrowFunctionKey)!)
        case kVK_RightArrow: return String(UnicodeScalar(NSRightArrowFunctionKey)!)
        case kVK_UpArrow: return String(UnicodeScalar(NSUpArrowFunctionKey)!)
        case kVK_DownArrow: return String(UnicodeScalar(NSDownArrowFunctionKey)!)
        case kVK_Escape: return "\u{001B}"
        case kVK_F1: return String(UnicodeScalar(NSF1FunctionKey)!)
        case kVK_F2: return String(UnicodeScalar(NSF2FunctionKey)!)
        case kVK_F3: return String(UnicodeScalar(NSF3FunctionKey)!)
        case kVK_F4: return String(UnicodeScalar(NSF4FunctionKey)!)
        case kVK_F5: return String(UnicodeScalar(NSF5FunctionKey)!)
        case kVK_F6: return String(UnicodeScalar(NSF6FunctionKey)!)
        case kVK_F7: return String(UnicodeScalar(NSF7FunctionKey)!)
        case kVK_F8: return String(UnicodeScalar(NSF8FunctionKey)!)
        case kVK_F9: return String(UnicodeScalar(NSF9FunctionKey)!)
        case kVK_F10: return String(UnicodeScalar(NSF10FunctionKey)!)
        case kVK_F11: return String(UnicodeScalar(NSF11FunctionKey)!)
        case kVK_F12: return String(UnicodeScalar(NSF12FunctionKey)!)
        default:
            let stripped = display.trimmingCharacters(in: CharacterSet(charactersIn: "⌃⌥⇧⌘"))
            guard stripped.count == 1, let ch = stripped.lowercased().first else { return nil }
            return String(ch)
        }
    }
}
