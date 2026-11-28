import AppKit
import AgentBotCore

/// AppKit `NSEvent` 到 `KeyboardShortcutMatcher` 的薄适配层
extension ShortcutModifiers {
    init(_ flags: NSEvent.ModifierFlags) {
        var result: ShortcutModifiers = []
        if flags.contains(.command) { result.insert(.command) }
        if flags.contains(.control) { result.insert(.control) }
        if flags.contains(.option) { result.insert(.option) }
        if flags.contains(.shift) { result.insert(.shift) }
        self = result
    }
}

extension KeyboardShortcutMatcher {
    /// 供 AppKit 视图直接解析浮层/菜单的列表导航按键（自动过滤 CapsLock / Fn / NumericPad 杂项标志）
    static func listNavigation(
        for event: NSEvent,
        acceptTab: Bool = false,
        acceptHorizontal: Bool = false
    ) -> ListNavigationAction? {
        listNavigation(
            keyCode: event.keyCode,
            characters: event.charactersIgnoringModifiers,
            modifiers: ShortcutModifiers(event.modifierFlags),
            acceptTab: acceptTab,
            acceptHorizontal: acceptHorizontal
        )
    }

    /// 供 `AppDelegate` 统一解析应用内窗口快捷键
    static func appAction(for event: NSEvent, scope: AppShortcutScope) -> AppShortcutAction? {
        appAction(
            keyCode: event.keyCode,
            characters: event.charactersIgnoringModifiers,
            modifiers: ShortcutModifiers(event.modifierFlags),
            scope: scope
        )
    }

    /// 供 `ComposerNSTextView` 解析输入框标准控制键编辑（`⌃J` / `⌃W` / `⌃U`）
    static func composerEditAction(for event: NSEvent) -> ComposerEditAction? {
        composerEditAction(
            keyCode: event.keyCode,
            characters: event.charactersIgnoringModifiers,
            modifiers: ShortcutModifiers(event.modifierFlags)
        )
    }
}
