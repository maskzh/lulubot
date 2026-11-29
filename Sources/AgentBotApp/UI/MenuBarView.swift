import AgentBotCore
import AppKit
import Carbon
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

        let renderer = ImageRenderer(content: BotAvatar(bot: bot, size: iconSize))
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

/// 菜单栏原生菜单：打开主窗口 + Bots 列表（带 Bot 头像与全局快捷键）+ 设置 + 退出
struct MenuBarView: View {
    @Bindable var state: AppState
    let onOpenChat: () -> Void
    let onOpenBotChat: (Bot) -> Void
    let onOpenSettings: () -> Void

    var body: some View {
        let _ = state.featureSettings.language
        Button(action: onOpenChat) {
            Label {
                Text(L("打开 \(L10n.appName)", "Open \(L10n.appName)"))
            } icon: {
                Image(nsImage: MenuBarItemIconCache.appIcon)
            }
        }
        .optionalKeyboardShortcut(state.quickEntryHotKey?.swiftUIKeyboardShortcut)

        if !state.bots.isEmpty {
            Divider()
            ForEach(state.bots) { bot in
                Button {
                    onOpenBotChat(bot)
                } label: {
                    Label {
                        Text(bot.name)
                    } icon: {
                        Image(nsImage: MenuBarItemIconCache.botAvatar(for: bot))
                    }
                }
                .optionalKeyboardShortcut(bot.hotKey?.swiftUIKeyboardShortcut)
            }
        }

        Divider()

        Button(action: onOpenSettings) {
            Label {
                Text(L("设置", "Settings"))
            } icon: {
                if let img = MenuBarItemIconCache.symbol("gearshape") {
                    Image(nsImage: img)
                }
            }
        }
        .keyboardShortcut(",")

        Button {
            NSApp.terminate(nil)
        } label: {
            Label {
                Text(L("退出 \(L10n.appName)", "Quit \(L10n.appName)"))
            } icon: {
                if let img = MenuBarItemIconCache.symbol("power") {
                    Image(nsImage: img)
                }
            }
        }
        .keyboardShortcut("q")
    }
}

private extension View {
    @ViewBuilder
    func optionalKeyboardShortcut(_ shortcut: KeyboardShortcut?) -> some View {
        if let shortcut {
            self.keyboardShortcut(shortcut)
        } else {
            self
        }
    }
}

private extension HotKeyCombo {
    /// 将 Carbon 全局快捷键映射为 SwiftUI 原生菜单栏右对齐快捷键展示（如 ⌥Space、⌥1、⇧⌘A）
    var swiftUIKeyboardShortcut: KeyboardShortcut? {
        guard let key = keyEquivalent else { return nil }
        var mods: SwiftUI.EventModifiers = []
        if modifiers & UInt32(cmdKey) != 0 { mods.insert(.command) }
        if modifiers & UInt32(optionKey) != 0 { mods.insert(.option) }
        if modifiers & UInt32(controlKey) != 0 { mods.insert(.control) }
        if modifiers & UInt32(shiftKey) != 0 { mods.insert(.shift) }
        return KeyboardShortcut(key, modifiers: mods)
    }

    private var keyEquivalent: KeyEquivalent? {
        switch Int(keyCode) {
        case kVK_Space: return .space
        case kVK_Return: return .return
        case kVK_Tab: return .tab
        case kVK_Delete: return .delete
        case kVK_ForwardDelete: return .deleteForward
        case kVK_LeftArrow: return .leftArrow
        case kVK_RightArrow: return .rightArrow
        case kVK_UpArrow: return .upArrow
        case kVK_DownArrow: return .downArrow
        case kVK_Escape: return .escape
        case kVK_F1: return KeyEquivalent(Character(UnicodeScalar(0xF704)!))
        case kVK_F2: return KeyEquivalent(Character(UnicodeScalar(0xF705)!))
        case kVK_F3: return KeyEquivalent(Character(UnicodeScalar(0xF706)!))
        case kVK_F4: return KeyEquivalent(Character(UnicodeScalar(0xF707)!))
        case kVK_F5: return KeyEquivalent(Character(UnicodeScalar(0xF708)!))
        case kVK_F6: return KeyEquivalent(Character(UnicodeScalar(0xF709)!))
        case kVK_F7: return KeyEquivalent(Character(UnicodeScalar(0xF70A)!))
        case kVK_F8: return KeyEquivalent(Character(UnicodeScalar(0xF70B)!))
        case kVK_F9: return KeyEquivalent(Character(UnicodeScalar(0xF70C)!))
        case kVK_F10: return KeyEquivalent(Character(UnicodeScalar(0xF70D)!))
        case kVK_F11: return KeyEquivalent(Character(UnicodeScalar(0xF70E)!))
        case kVK_F12: return KeyEquivalent(Character(UnicodeScalar(0xF70F)!))
        default:
            let stripped = display.trimmingCharacters(in: CharacterSet(charactersIn: "⌃⌥⇧⌘"))
            guard stripped.count == 1, let ch = stripped.lowercased().first else { return nil }
            return KeyEquivalent(ch)
        }
    }
}
