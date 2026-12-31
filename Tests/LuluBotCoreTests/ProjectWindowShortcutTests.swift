import Testing
@testable import LuluBotCore

@Suite("项目独立窗口快捷键")
struct ProjectWindowShortcutTests {
    private enum K {
        static let ansiD: UInt16 = 2
        static let ansiW: UInt16 = 13
        static let ansiR: UInt16 = 15
        static let ansiT: UInt16 = 17
        static let ansiEqual: UInt16 = 24
        static let ansiMinus: UInt16 = 27
        static let ansi0: UInt16 = 29
        static let ansiO: UInt16 = 31
        static let ansiI: UInt16 = 34
        static let ansiP: UInt16 = 35
        static let ansiN: UInt16 = 45
        static let ansiL: UInt16 = 37
        static let ansiPeriod: UInt16 = 47
        static let ansiSlash: UInt16 = 44
        static let ansiU: UInt16 = 32
        static let ansiK: UInt16 = 40
        static let ansiComma: UInt16 = 43
        static let tab: UInt16 = 48
        static let ansiF: UInt16 = 3
        static let ansi1: UInt16 = 18
        static let ansi2: UInt16 = 19
        static let ansi3: UInt16 = 20
        static let ansi4: UInt16 = 21
        static let ansi9: UInt16 = 25
    }

    private func action(_ keyCode: UInt16, _ characters: String?, _ modifiers: ShortcutModifiers, _ scope: AppShortcutScope) -> AppShortcutAction? {
        KeyboardShortcutMatcher.appAction(keyCode: keyCode, characters: characters, modifiers: modifiers, scope: scope)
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

    @Test("主窗口项目空态：保留导航、搜索、新建与窗口通用快捷键，屏蔽对话专属动作")
    func mainProjectsEmptyScope() {
        let scope = AppShortcutScope.mainProjectsEmpty
        #expect(action(K.ansi1, "1", .command, scope) == .selectMainSection(0))
        #expect(action(K.ansi2, "2", .command, scope) == .selectMainSection(1))
        #expect(action(K.ansi3, "3", .command, scope) == .selectMainSection(2))
        #expect(action(K.ansiF, "f", .command, scope) == .focusSidebarSearch)
        #expect(action(K.ansiSlash, "/", .command, scope) == .showShortcuts)
        #expect(action(K.ansiComma, ",", .command, scope) == .openSettings)
        #expect(action(K.ansiW, "w", .command, scope) == .closeWindow)
        #expect(action(12, "q", .command, scope) == .quitApp)
        #expect(action(K.ansiN, "n", .command, scope) == .newThread)
        #expect(action(K.ansiN, "n", [.command, .shift], scope) == .newProject)
        #expect(action(K.ansiN, "n", [.command, .control], scope) == .newBot)
        #expect(action(K.ansiO, "o", [.command, .option], scope) == .togglePopoutWindow)

        #expect(action(K.ansiK, "k", .command, scope) == nil)
        #expect(action(K.ansiU, "u", .command, scope) == nil)
        #expect(action(K.ansiL, "l", .command, scope) == nil)
        #expect(action(K.ansiPeriod, ".", .command, scope) == nil)
        #expect(action(K.ansiN, "n", [.command, .option], scope) == nil)
        #expect(action(K.ansiT, "t", [.command, .option], scope) == nil)
        #expect(action(K.ansiD, "d", [.command, .option], scope) == nil)
        #expect(action(K.ansiI, "i", .command, scope) == nil)
        #expect(action(K.ansiR, "r", [.command, .shift], scope) == nil)
        #expect(action(K.tab, "\t", .control, scope) == nil)
        #expect(action(33, "[", [.command, .shift], scope) == nil)
        #expect(action(30, "]", [.command, .shift], scope) == nil)
        #expect(action(K.ansiEqual, "+", [.command, .shift], scope) == nil)
        #expect(action(K.ansiMinus, "-", .command, scope) == nil)
        #expect(action(K.ansi0, "0", .command, scope) == nil)
    }

    @Test("主窗口制品页：只保留导航、搜索、新建项目 / Bot 与窗口通用快捷键")
    func mainArtifactsScope() {
        let scope = AppShortcutScope.mainArtifacts
        #expect(action(K.ansi1, "1", .command, scope) == .selectMainSection(0))
        #expect(action(K.ansi3, "3", .command, scope) == .selectMainSection(2))
        #expect(action(K.ansiF, "f", .command, scope) == .focusSidebarSearch)
        #expect(action(K.ansiSlash, "/", .command, scope) == .showShortcuts)
        #expect(action(K.ansiComma, ",", .command, scope) == .openSettings)
        #expect(action(K.ansiW, "w", .command, scope) == .closeWindow)
        #expect(action(12, "q", .command, scope) == .quitApp)
        #expect(action(K.ansiN, "n", [.command, .shift], scope) == .newProject)
        #expect(action(K.ansiN, "n", [.command, .control], scope) == .newBot)

        #expect(action(K.ansiN, "n", .command, scope) == nil)
        #expect(action(K.ansiO, "o", [.command, .option], scope) == nil)
        #expect(action(K.ansiN, "n", [.command, .option], scope) == nil)
        #expect(action(K.ansiT, "t", [.command, .option], scope) == nil)
        #expect(action(K.ansiK, "k", .command, scope) == nil)
        #expect(action(K.ansiU, "u", .command, scope) == nil)
        #expect(action(K.ansiL, "l", .command, scope) == nil)
        #expect(action(K.ansiPeriod, ".", .command, scope) == nil)
        #expect(action(K.ansiD, "d", [.command, .option], scope) == nil)
        #expect(action(K.ansiI, "i", .command, scope) == nil)
        #expect(action(K.ansiR, "r", .command, scope) == nil)
        #expect(action(K.ansiR, "r", [.command, .shift], scope) == nil)
        #expect(action(K.tab, "\t", .control, scope) == nil)
        #expect(action(33, "[", [.command, .shift], scope) == nil)
        #expect(action(30, "]", [.command, .shift], scope) == nil)
        #expect(action(K.ansiEqual, "+", [.command, .shift], scope) == nil)
        #expect(action(K.ansiMinus, "-", .command, scope) == nil)
        #expect(action(K.ansi0, "0", .command, scope) == nil)
    }

    @Test("网页制品预览窗：⌘R 刷新网页，同时保留 ⌘W / ⌘, / ⌘Q")
    func artifactWebScope() {
        let scope = AppShortcutScope.artifactWeb
        #expect(action(K.ansiR, "r", .command, scope) == .reloadArtifactWeb)
        #expect(action(K.ansiW, "w", .command, scope) == .closeWindow)
        #expect(action(K.ansiComma, ",", .command, scope) == .openSettings)
        #expect(action(12, "q", .command, scope) == .quitApp)

        #expect(action(K.ansiN, "n", .command, scope) == nil)
        #expect(action(K.ansiN, "n", [.command, .shift], scope) == nil)
        #expect(action(K.ansiN, "n", [.command, .control], scope) == nil)
        #expect(action(K.ansiF, "f", .command, scope) == nil)
        #expect(action(K.ansiK, "k", .command, scope) == nil)
        #expect(action(K.ansiSlash, "/", .command, scope) == nil)
        #expect(action(K.ansi1, "1", .command, scope) == nil)
        #expect(action(K.ansiO, "o", [.command, .option], scope) == nil)
        #expect(action(K.ansiD, "d", [.command, .option], scope) == nil)
        #expect(action(K.ansiI, "i", .command, scope) == nil)
        #expect(action(K.ansiR, "r", [.command, .shift], scope) == nil)
        #expect(action(K.tab, "\t", .control, scope) == nil)
        #expect(action(K.ansiEqual, "+", [.command, .shift], scope) == nil)
    }

    @Test("独立 Bot / 项目窗口补齐详情、重命名与完成项目会话，并屏蔽跨作用域新动作")
    func standaloneScopeNewActions() {
        let bot = AppShortcutScope.standaloneBot
        #expect(action(K.ansiI, "i", .command, bot) == .toggleBotInfo)
        #expect(action(K.ansiR, "r", [.command, .shift], bot) == .renameCurrentThread)
        #expect(action(K.ansiD, "d", [.command, .option], bot) == nil)
        #expect(action(K.ansiN, "n", [.command, .shift], bot) == nil)
        #expect(action(K.ansiN, "n", [.command, .control], bot) == nil)
        #expect(action(K.ansiF, "f", .command, bot) == nil)
        #expect(action(K.ansiR, "r", .command, bot) == nil)

        let project = AppShortcutScope.standaloneProject
        #expect(action(K.ansiI, "i", .command, project) == .toggleBotInfo)
        #expect(action(K.ansiR, "r", [.command, .shift], project) == .renameCurrentThread)
        #expect(action(K.ansiD, "d", [.command, .option], project) == .completeProjectThread)
        #expect(action(K.ansiN, "n", [.command, .option], project) == nil)
        #expect(action(K.ansiN, "n", [.command, .shift], project) == nil)
        #expect(action(K.ansiN, "n", [.command, .control], project) == nil)
        #expect(action(K.ansiF, "f", .command, project) == nil)
        #expect(action(K.ansiR, "r", .command, project) == nil)

        // 主窗口对话态同样支持完成项目会话、Bot 详情与重命名
        #expect(action(K.ansiD, "d", [.command, .option], .mainChat) == .completeProjectThread)
        #expect(action(K.ansiI, "i", .command, .mainChat) == .toggleBotInfo)
        #expect(action(K.ansiR, "r", [.command, .shift], .mainChat) == .renameCurrentThread)

        // 主窗口三个作用域都算主窗口作用域；⌘/ 在项目空态与制品页同样可用（避免只判断 mainChat 漏掉）
        for scope in [AppShortcutScope.mainChat, .mainProjectsEmpty, .mainArtifacts] {
            #expect(KeyboardShortcutMatcher.isMainWindowScope(scope))
            #expect(KeyboardShortcutMatcher.allows(.showShortcuts, scope: scope))
        }
        for scope in [AppShortcutScope.standaloneBot, .standaloneProject, .artifactWeb, .settings, .other] {
            #expect(!KeyboardShortcutMatcher.isMainWindowScope(scope))
        }
        #expect(action(K.ansiSlash, "/", .command, .mainProjectsEmpty) == .showShortcuts)
        #expect(action(K.ansiSlash, "/", .command, .mainArtifacts) == .showShortcuts)

        // 主菜单栏作用域校验与快捷键解析同源
        #expect(KeyboardShortcutMatcher.allows(.newProject, scope: .mainArtifacts))
        #expect(KeyboardShortcutMatcher.allows(.newBot, scope: .mainProjectsEmpty))
        #expect(!KeyboardShortcutMatcher.allows(.newProject, scope: .standaloneProject))
        #expect(KeyboardShortcutMatcher.allows(.reloadArtifactWeb, scope: .artifactWeb))
        #expect(!KeyboardShortcutMatcher.allows(.reloadArtifactWeb, scope: .mainChat))
        #expect(KeyboardShortcutMatcher.allows(.openSettings, scope: .other))
    }
}
