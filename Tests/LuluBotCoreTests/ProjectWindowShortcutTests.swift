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
    }

    @Test("项目独立窗口支持置顶、回到主窗口、新建会话、终端与循环切换会话")
    func projectWindowActions() {
        let scope = AppShortcutScope.standaloneProject
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.ansiP, characters: "p", modifiers: [.command, .option], scope: scope) == .toggleWindowPin)
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.ansiO, characters: "o", modifiers: [.command, .option], scope: scope) == .togglePopoutWindow)
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.ansiN, characters: "n", modifiers: [.command, .option], scope: scope) == .newThread)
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
}
