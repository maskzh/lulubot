import AppKit
import Carbon
import Foundation
import LuluBotCore

/// 独立菜单栏 Helper 进程（纯 .accessory / LSUIElement = true）：
/// 永远不切换 .regular，确保 macOS 全屏 Space 中菜单栏图标 100% 稳定显示与点击展开。
/// 绑定主进程 PID，主进程退出或崩溃时自动退出。
@MainActor
final class MenuBarHelperDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let store = BotStore()
    private let menu = NSMenu()
    private var statusItem: NSStatusItem?
    private var bots: [Bot] = []
    private var quickEntryHotKey: HotKeyCombo?
    private var hasActiveTasks = false
    private var parentPid: pid_t = 0
    private var parentMonitor: DispatchSourceProcess?

    /// 16pt 菜单项图标尺寸
    private static let itemIconSize: CGFloat = 16
    /// 菜单栏状态图标画布边长（pt）
    private static let barIconCanvas = 18
    /// 活跃状态角标尺寸（pt）
    private static let badgeSize = 4
    /// @1x 简化鹿鹿网格（与 MenuBarIcon 一致）
    private static let grid1x = [
        "F...........F",
        "F.F.......F.F",
        "FFFFF...FFFFF",
        "....F...F....",
        "....FFFFF....",
        "FFFFFFFFFF...",
        "FFFFFFFFFFFF.",
        "...FFFFHHFFFF",
        "...FFFFHHFFFF",
        "...FFFFFFFFF.",
        "...FFFFFFFF..",
        ".....FFFF....",
        ".....FFFF....",
        ".....FFFF....",
    ]

    private lazy var idleIcon = makeStatusIcon(hasActivityBadge: false)
    private lazy var activeIcon = makeStatusIcon(hasActivityBadge: true)
    private var avatarCache: [String: NSImage] = [:]
    private var symbolCache: [String: NSImage] = [:]

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        attachParentExitMonitor()
        reloadStore()

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        menu.delegate = self
        item.menu = menu
        statusItem = item
        updateStatusButtonIcon()

        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(
            forName: Notification.Name(BotStore.changedNotificationName),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.reloadStore()
            }
        }
        dnc.addObserver(
            forName: Notification.Name(MenuBarIPC.stateNotificationName),
            object: nil,
            queue: .main
        ) { [weak self] note in
            let payload = note.object as? String ?? ""
            MainActor.assumeIsolated {
                guard let self else { return }
                if let active = MenuBarIPC.decodeHasActiveTasks(from: payload), self.hasActiveTasks != active {
                    self.hasActiveTasks = active
                    self.updateStatusButtonIcon()
                }
                self.reloadStore()
            }
        }
    }

    private func attachParentExitMonitor() {
        let args = CommandLine.arguments
        guard let idx = args.firstIndex(of: "--parent-pid"),
              args.indices.contains(idx + 1),
              let pid = pid_t(args[idx + 1]),
              pid > 1 else { return }
        parentPid = pid
        if kill(pid, 0) != 0 {
            NSApp.terminate(nil)
            return
        }
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        source.setEventHandler {
            NSApp.terminate(nil)
        }
        source.resume()
        parentMonitor = source
    }

    private func reloadStore() {
        let settings = store.loadFeatureSettings()
        L10n.preferredLanguage = settings.language
        quickEntryHotKey = settings.quickEntryHotKey
        bots = store.loadBots()
        statusItem?.button?.setAccessibilityTitle(L10n.appName)
    }

    private func updateStatusButtonIcon() {
        statusItem?.button?.image = hasActiveTasks ? activeIcon : idleIcon
        statusItem?.button?.imagePosition = .imageOnly
    }

    // MARK: - NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        reloadStore()
        menu.removeAllItems()

        let openItem = NSMenuItem(
            title: L("打开 \(L10n.appName)", "Open \(L10n.appName)"),
            action: #selector(handleOpenChat),
            keyEquivalent: ""
        )
        openItem.target = self
        openItem.apply(hotKey: quickEntryHotKey)
        menu.addItem(openItem)

        if !bots.isEmpty {
            menu.addItem(.separator())
            for (index, bot) in bots.enumerated() {
                let item = NSMenuItem(
                    title: bot.name,
                    action: #selector(handleOpenBot(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.tag = index
                item.image = botAvatar(for: bot)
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
        settingsItem.image = symbol("gearshape")
        menu.addItem(settingsItem)

        let quitItem = NSMenuItem(
            title: L("退出 \(L10n.appName)", "Quit \(L10n.appName)"),
            action: #selector(handleQuit),
            keyEquivalent: "q"
        )
        quitItem.keyEquivalentModifierMask = [.command]
        quitItem.target = self
        quitItem.image = symbol("power")
        menu.addItem(quitItem)
    }

    /// 宿主 LuluBot.app 路径（LuluBot.app/Contents/Helpers/LuluBotMenuBar.app 向上 3 级）
    private var hostAppURL: URL? {
        let candidate = Bundle.main.bundleURL
            .deletingLastPathComponent() // Helpers
            .deletingLastPathComponent() // Contents
            .deletingLastPathComponent() // LuluBot.app
        return candidate.pathExtension == "app" ? candidate : nil
    }

    @objc private func handleOpenChat() {
        openInHostApp(deepLink: "lulu://open", fallbackAction: .openChat)
    }

    @objc private func handleOpenBot(_ sender: NSMenuItem) {
        guard bots.indices.contains(sender.tag) else { return }
        // Bot 独立窗口允许直接在当前全屏 Space 上方打开，不切走全屏 Space
        postAction(.openBot(id: bots[sender.tag].id))
    }

    @objc private func handleOpenSettings() {
        openInHostApp(deepLink: "lulu://settings", fallbackAction: .openSettings)
    }

    @objc private func handleQuit() {
        postAction(.quitCompletely)
    }

    /// 打开主窗口 / 设置需从全屏 Space 切回桌面 Space：走 LaunchServices（NSWorkspace.open with activates=true）
    /// 由系统级权限激活宿主 App 并切换 Space，绕开 macOS 14+ 对后台进程 NSApp.activate() 的协作式激活限制
    private func openInHostApp(deepLink: String, fallbackAction: MenuBarIPC.Action) {
        guard let url = URL(string: deepLink), let appURL = hostAppURL else {
            postAction(fallbackAction)
            return
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: config) { _, error in
            if error != nil {
                Task { @MainActor in
                    self.postAction(fallbackAction)
                }
            }
        }
    }

    private func postAction(_ action: MenuBarIPC.Action) {
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name(MenuBarIPC.actionNotificationName),
            object: action.rawPayload,
            userInfo: nil,
            deliverImmediately: true
        )
    }

    // MARK: - 图标绘制（纯 CoreGraphics / AppKit，零 SwiftUI 开销）

    private func symbol(_ name: String) -> NSImage? {
        if let cached = symbolCache[name] { return cached }
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
        guard let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(config) else { return nil }
        img.isTemplate = true
        symbolCache[name] = img
        return img
    }

    private func makeStatusIcon(hasActivityBadge: Bool) -> NSImage {
        let image = NSImage(size: NSSize(width: Self.barIconCanvas, height: Self.barIconCanvas))
        for scale in [1, 2] {
            let side = Self.barIconCanvas * scale
            let grid = scale == 2 ? FawnFacePainter.grid : Self.grid1x
            guard let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
            ), let ctx = NSGraphicsContext(bitmapImageRep: rep)?.cgContext else { continue }
            rep.size = NSSize(width: Self.barIconCanvas, height: Self.barIconCanvas)
            ctx.translateBy(x: 0, y: CGFloat(side))
            ctx.scaleBy(x: 1, y: -1)
            let cols = grid[0].count, rows = grid.count
            let rect = CGRect(x: (side - cols) / 2, y: (side - rows) / 2, width: cols, height: rows)
            let black = NSColor.black.cgColor
            FawnFacePainter.draw(grid, in: ctx, rect: rect) { "KWH.".contains($0) ? nil : black }
            if hasActivityBadge {
                let d = Self.badgeSize * scale, x = side - d, y = side - d
                ctx.setShouldAntialias(false)
                ctx.setFillColor(black)
                ctx.fill(CGRect(x: x + scale, y: y, width: d - 2 * scale, height: d))
                ctx.fill(CGRect(x: x, y: y + scale, width: d, height: d - 2 * scale))
            }
            image.addRepresentation(rep)
        }
        image.isTemplate = true
        image.accessibilityDescription = L10n.appName
        return image
    }

    private func botAvatar(for bot: Bot) -> NSImage {
        let key = "\(bot.id)|\(bot.name)|\(bot.avatar ?? "")"
        if let cached = avatarCache[key] { return cached }
        if avatarCache.count > 64 { avatarCache.removeAll(keepingCapacity: true) }

        let size = Self.itemIconSize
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
        let gfx = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current = gfx
        gfx?.imageInterpolation = .high

        let bounds = NSRect(x: 0, y: 0, width: size, height: size)
        if bot.usesLuluAvatar, let ctx = gfx?.cgContext {
            ctx.saveGState()
            ctx.addEllipse(in: bounds)
            ctx.clip()
            ctx.setFillColor(CGColor(srgbRed: 0.69, green: 0.42, blue: 0.19, alpha: 0.16))
            ctx.fill(bounds)
            ctx.translateBy(x: 0, y: size)
            ctx.scaleBy(x: 1, y: -1)
            let cell = size / CGFloat(FawnFacePainter.rows)
            let rect = CGRect(
                x: size / 2 - FawnFacePainter.centroidX * cell,
                y: 0,
                width: CGFloat(FawnFacePainter.columns) * cell,
                height: size
            )
            FawnFacePainter.drawCharacter(in: ctx, rect: rect)
            ctx.restoreGState()
        } else if let path = bot.avatar, path.hasPrefix("/"), let src = NSImage(contentsOfFile: path) {
            NSBezierPath(ovalIn: bounds).addClip()
            src.draw(in: bounds)
        } else if let emoji = bot.avatar, !emoji.hasPrefix("/") {
            NSColor.quaternaryLabelColor.setFill()
            NSBezierPath(ovalIn: bounds).fill()
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: size * 0.56)]
            let str = NSAttributedString(string: emoji, attributes: attrs)
            let s = str.size()
            str.draw(at: NSPoint(x: (size - s.width) / 2, y: (size - s.height) / 2))
        } else {
            NSColor(srgbRed: 0.69, green: 0.42, blue: 0.19, alpha: 1).setFill()
            NSBezierPath(ovalIn: bounds).fill()
            let letter = String(bot.name.prefix(1)).uppercased()
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: size * 0.44, weight: .semibold),
                .foregroundColor: NSColor.white
            ]
            let str = NSAttributedString(string: letter, attributes: attrs)
            let s = str.size()
            str.draw(at: NSPoint(x: (size - s.width) / 2, y: (size - s.height) / 2))
        }

        NSGraphicsContext.restoreGraphicsState()
        let img = NSImage(size: NSSize(width: size, height: size))
        img.addRepresentation(rep)
        img.isTemplate = false
        avatarCache[key] = img
        return img
    }
}

private extension NSMenuItem {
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

let app = NSApplication.shared
let delegate = MenuBarHelperDelegate()
app.delegate = delegate
app.run()
