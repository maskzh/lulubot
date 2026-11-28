import AgentBotCore
import Carbon
import SwiftUI

/// 菜单栏原生菜单：打开主窗口 + Bots 列表（对齐系统右栏显示各自全局快捷键）+ 设置 + 退出
struct MenuBarView: View {
    @Bindable var state: AppState
    let onOpenChat: () -> Void
    let onOpenBotChat: (Bot) -> Void
    let onOpenSettings: () -> Void

    var body: some View {
        Button("打开 AgentBot", systemImage: "bubble.left.and.text.bubble.right", action: onOpenChat)
            .optionalKeyboardShortcut(state.quickEntryHotKey?.swiftUIKeyboardShortcut)

        if !state.bots.isEmpty {
            Divider()
            ForEach(state.bots) { bot in
                Button {
                    onOpenBotChat(bot)
                } label: {
                    Label(bot.name, systemImage: botIcon(bot))
                }
                .optionalKeyboardShortcut(bot.hotKey?.swiftUIKeyboardShortcut)
            }
        }

        Divider()

        Button("设置", systemImage: "gearshape", action: onOpenSettings)
            .keyboardShortcut(",")
        Button("退出 AgentBot", systemImage: "power") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }

    private func botIcon(_ bot: Bot) -> String {
        switch state.status(of: bot).state {
        case .working, .running: return "ellipsis.circle"
        case .blocked: return "exclamationmark.circle"
        case .idle, .offline: return "person.circle"
        }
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
