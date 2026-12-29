import Testing
@testable import LuluBotCore

@Suite("项目独立窗口快捷键")
struct ProjectWindowShortcutTests {
    private enum K {
        static let ansiW: UInt16 = 13
        static let ansiR: UInt16 = 15
        static let ansiT: UInt16 = 17
        static let ansiO: UInt16 = 31
        static let ansiP: UInt16 = 35
        static let ansiN: UInt16 = 45
        static let ansiL: UInt16 = 37
        static let ansiPeriod: UInt16 = 47
        static let ansiSlash: UInt16 = 44
        static let ansiU: UInt16 = 32
        static let ansiK: UInt16 = 40
        static let tab: UInt16 = 48
        static let ansiF: UInt16 = 3
        static let ansi1: UInt16 = 18
        static let ansi4: UInt16 = 21
        static let ansi9: UInt16 = 25
    }

    @Test("项目独立窗口支持置顶、回到主窗口、新建会话、终端与循环切换会话")
    func projectWindowActions() {
        let scope = AppShortcutScope.standaloneProject
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.ansiP, characters: "p", modifiers: [.command, .option], scope: scope) == .toggleWindowPin)
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.ansiO, characters: "o", modifiers: [.command, .option], scope: scope) == .togglePopoutWindow)
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.ansiN, characters: "n", modifiers: .command, scope: scope) == .newThread)
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.ansiT, characters: "t", modifiers: [.command, .option], scope: scope) == .openSessionTerminal)
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.tab, characters: "\t", modifiers: .control, scope: scope) == .selectNextBot)
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.tab, characters: "\t", modifiers: [.control, .shift], scope: scope) == .selectPreviousBot)
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.ansiK, characters: "k", modifiers: .command, scope: scope) == .toggleMoreMenu)
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.ansiU, characters: "u", modifiers: .command, scope: scope) == .toggleAddMenu)
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.ansiL, characters: "l", modifiers: .command, scope: scope) == .focusComposer)
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.ansiPeriod, characters: ".", modifiers: .command, scope: scope) == .stopRunningTask)
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.ansiSlash, characters: "/", modifiers: .command, scope: scope) == .showShortcuts)
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.ansiW, characters: "w", modifiers: .command, scope: scope) == .closeWindow)
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.ansiF, characters: "f", modifiers: .command, scope: scope) == nil)
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.ansiR, characters: "r", modifiers: [.command, .option], scope: scope) == nil)
    }

    @Test("项目独立窗口支持 ⌘1–9 按序号切换会话")
    func projectWindowThreadIndexShortcuts() {
        let scope = AppShortcutScope.standaloneProject
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.ansi1, characters: "1", modifiers: .command, scope: scope) == .selectProjectThreadIndex(0))
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.ansi4, characters: "4", modifiers: .command, scope: scope) == .selectProjectThreadIndex(3))
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.ansi9, characters: "9", modifiers: .command, scope: scope) == .selectProjectThreadIndex(8))
        // 独立 Bot 窗口不支持序号切换；主窗口仅 ⌘1–3 切换一级入口，⌘4 不响应
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.ansi1, characters: "1", modifiers: .command, scope: .standaloneBot) == nil)
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.ansi4, characters: "4", modifiers: .command, scope: .mainChat) == nil)
    }
}
