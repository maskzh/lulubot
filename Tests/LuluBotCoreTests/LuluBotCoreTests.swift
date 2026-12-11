import Foundation
import Testing
@testable import LuluBotCore

@Suite("LuluBotCore 核心能力测试", .serialized)
struct LuluBotCoreTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lulubot-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("Markdown 纯文本预览：去掉标记，多块合成一行")
    func markdownPlainPreview() {
        let markdown = """
        ## 今天的安排

        1. **10:00** 产品评审
        2. 发 `0.6.2` 的[说明](https://example.com)

        ```bash
        lulubot status
        ```
        """
        #expect(MarkdownDocument.plainPreview(markdown) == "今天的安排 10:00 产品评审 发 0.6.2 的说明 lulubot status")
        #expect(MarkdownDocument.plainPreview("  ") == "")
    }

    @Test("数据目录分类：状态 JSON 进 state/，记忆进 memory/，socket/锁/令牌进 run/，日志进 logs/，根目录不散落文件")
    func dataDirectoryLayout() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = BotStore(rootURL: root)
        try store.bootstrap()
        try store.upsertBot(Bot(name: "Demo", agentId: "claude-code", workspacePath: root.appendingPathComponent("bots/demo").path))
        _ = try MCPHTTPAccess.loadOrCreateToken(in: store.runDirURL)

        #expect(store.botsFileURL.deletingLastPathComponent() == store.stateDirURL)
        #expect(store.tasksFileURL.deletingLastPathComponent() == store.stateDirURL)
        #expect(store.memoryDatabaseURL.path == root.appendingPathComponent("memory/memory.db").path)
        #expect(store.memoryHomeURL.path == root.appendingPathComponent("memory/home").path)
        let looseFiles = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true }
        #expect(looseFiles.isEmpty, "根目录不应有散落文件：\(looseFiles.map(\.lastPathComponent))")
        #expect(FileManager.default.fileExists(atPath: store.runDirURL.appendingPathComponent("store.lock").path))
        #expect(FileManager.default.fileExists(atPath: store.runDirURL.appendingPathComponent("mcp-token").path))
    }

    @Test("头像图片随 Bot 清理：换头像删掉旧图，删除 Bot 删掉它的头像，目录外的文件不动")
    func avatarFilesCleanedUp() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BotStore(rootURL: root)
        try FileManager.default.createDirectory(at: store.avatarsDirURL, withIntermediateDirectories: true)
        let first = store.avatarsDirURL.appendingPathComponent("a-1.png")
        let second = store.avatarsDirURL.appendingPathComponent("a-2.png")
        let outside = root.appendingPathComponent("outside.png")
        for url in [first, second, outside] { try Data([1]).write(to: url) }

        var bot = Bot(name: "Demo", agentId: "claude-code", workspacePath: root.appendingPathComponent("bots/demo").path)
        bot.avatar = first.path
        try store.upsertBot(bot)
        bot.avatar = second.path
        try store.upsertBot(bot)
        #expect(!FileManager.default.fileExists(atPath: first.path))

        bot.avatar = outside.path
        try store.upsertBot(bot)
        #expect(!FileManager.default.fileExists(atPath: second.path))
        try store.deleteBot(id: bot.id)
        #expect(FileManager.default.fileExists(atPath: outside.path))

        bot.avatar = first.path
        try Data([1]).write(to: first)
        try store.upsertBot(bot)
        try store.deleteBot(id: bot.id)
        #expect(!FileManager.default.fileExists(atPath: first.path))
    }

    @Test("BotStore 初始化不再生成内置收件箱技能")
    func bootstrapAndSkillDiscovery() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = BotStore(rootURL: root)
        try store.bootstrap()

        #expect(store.loadSharedMCPs().isEmpty)
        #expect(!store.listSharedSkills().contains(BotStore.retiredInboxSkillName))

        let bot = Bot(name: "Demo", agentId: ExternalAgent.agy.id, workspacePath: root.appendingPathComponent("bots/demo").path)
        try WorkspaceProvisioner.prepareWorkspace(
            for: bot,
            agent: ExternalAgent(id: "plain", name: "Plain", command: ["true"], integration: .codex),
            helpers: LuluBotHelpers(mcpPath: "/x/lulubot-mcp", memoryPath: nil),
            sharedMCPs: store.loadSharedMCPs(),
            sharedSkillsDir: store.sharedSkillsDirURL
        )
        let discovered = store.discoverAvailableSkills(for: bot)
        #expect(!discovered.contains(BotStore.retiredInboxSkillName))
    }

    @Test("@ 技能：Claude Code Bot 的用户技能取自 ~/.claude/skills，其余 Agent 取自 ~/.agents/skills")
    func userSkillsDirectories() {
        #expect(BotStore.userSkillsDir(for: .claudeCode).path.hasSuffix("/.claude/skills"))
        #expect(BotStore.userSkillsDir(for: .agy).path.hasSuffix("/.agents/skills"))
        #expect(BotStore.userSkillsDir(for: nil).path.hasSuffix("/.agents/skills"))
    }

    @Test("技能扫描：技能根目录是多层软链（如 ~/.claude/skills → ~/.agents/skills）、技能本身也是软链时都能列出")
    func skillsThroughChainedSymlinks() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let real = root.appendingPathComponent("real", isDirectory: true)
        let external = root.appendingPathComponent("external-skill", isDirectory: true)
        try fm.createDirectory(at: real.appendingPathComponent("plain-skill"), withIntermediateDirectories: true)
        try fm.createDirectory(at: external, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: real.appendingPathComponent("linked-skill"), withDestinationURL: external)
        try fm.createSymbolicLink(at: root.appendingPathComponent("middle"), withDestinationURL: real)
        let store = BotStore(rootURL: root)
        try fm.createDirectory(at: store.sharedSkillsDirURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: store.sharedSkillsDirURL, withDestinationURL: root.appendingPathComponent("middle"))

        #expect(store.listSharedSkills() == ["linked-skill", "plain-skill"])
    }

    @Test("ContextEnvelope 直接表达有效载荷与清理动作")
    func contextEnvelopePayloadLifecycle() {
        var env = ContextEnvelope(appName: "Safari", windowTitle: "GitHub")
        // 仅有窗口元信息无实质内容时不视作有效载荷
        #expect(!env.hasPayload)

        env.selectedText = "herdr-core"
        #expect(env.hasPayload)
        env.clearSelection()
        #expect(!env.hasPayload)
        #expect(env.appName == nil)

        env.screenshotTempPath = "/tmp/shot.png"
        #expect(env.hasPayload)
        env.clearScreenshot()
        #expect(!env.hasPayload)
    }

    @Test("writeInboxBundle 正确落盘 context.json、screenshot.png 与临时附件")
    func inboxBundlePersistence() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = BotStore(rootURL: root)
        try store.bootstrap()

        let workspace = root.appendingPathComponent("bots/demo", isDirectory: true)
        let bot = Bot(name: "Demo", agentId: ExternalAgent.agy.id, workspacePath: workspace.path)

        let fakeShot = root.appendingPathComponent("temp-shot.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: fakeShot)

        let fakePasted = root.appendingPathComponent("pasted.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: fakePasted)

        let context = ContextEnvelope(
            appName: "Finder",
            selectedText: "测试选中",
            screenshotTempPath: fakeShot.path,
            attachments: [
                ContextAttachment(
                    kind: .image,
                    displayName: "剪贴板图片",
                    pathOrURL: fakePasted.path,
                    isTemporary: true
                )
            ]
        )

        let task = try store.writeInboxBundle(for: bot, prompt: "[使用技能 x] 帮我总结", displayPrompt: "帮我总结", context: context)
        #expect(task.userFacingPrompt == "帮我总结")
        // 气泡回显用的上下文可以从落盘的 context.json 读回
        let reloaded = try #require(task.loadContext())
        #expect(reloaded.selectedText == "测试选中")
        #expect(reloaded.attachments.count == 1)
        #expect(reloaded.screenshotTempPath == "\(task.inboxDirPath)/screenshot.png")
        let fm = FileManager.default
        #expect(fm.fileExists(atPath: "\(task.inboxDirPath)/context.json"))
        #expect(fm.fileExists(atPath: "\(task.inboxDirPath)/screenshot.png"))
        #expect(fm.fileExists(atPath: "\(task.inboxDirPath)/prompt.md"))
        #expect(fm.fileExists(atPath: "\(task.inboxDirPath)/attachments"))
        #expect(store.loadTasks().first?.id == task.id)
    }

    @Test("EffectiveFeatures 门控与缺失权限汇总（缺失字段取默认值）")
    func featureGatingAndLegacyDecoding() throws {
        let legacyJSON = Data(#"{"enableSelectionCapture":true,"enableScreenshot":false,"enableVoiceInput":true}"#.utf8)
        let decoded = try JSONDecoder().decode(FeatureSettings.self, from: legacyJSON)
        #expect(decoded.enableSelectionCapture == true)
        #expect(decoded.enableSelectionPopup == true)
        #expect(decoded.enableScreenshot == false)
        #expect(decoded.enableReminders == true)
        #expect(decoded.enableCalendar == true)
        #expect(decoded.enableNotes == true)
        #expect(decoded.enableShortcuts == true)
        #expect(decoded.enableSystemControl == true)
        #expect(decoded.quickEntryHotKey == nil)

        var settings = FeatureSettings()
        let missingAll = FeaturePrerequisites(
            hasAccessibilityPermission: false,
            hasScreenRecordingPermission: false,
            hasRemindersPermission: false,
            hasCalendarsPermission: false
        )
        let gatedOff = EffectiveFeatures.evaluate(settings: settings, prerequisites: missingAll)
        #expect(!gatedOff.selectionCapture.isActive)
        #expect(!gatedOff.selectionPopup.isAvailable && !gatedOff.selectionPopup.isActive)
        #expect(gatedOff.selectionPopup.blockingPermission == .accessibility)
        #expect(!gatedOff.screenshot.isActive)
        #expect(!gatedOff.reminders.isAvailable && !gatedOff.reminders.isActive)
        #expect(gatedOff.reminders.blockingPermission == .reminders)
        #expect(!gatedOff.calendar.isAvailable && !gatedOff.calendar.isActive)
        #expect(gatedOff.calendar.blockingPermission == .calendars)
        #expect(gatedOff.missingPermissions == [.accessibility, .screenRecording])

        settings.enableScreenshot = false
        let partial = EffectiveFeatures.evaluate(settings: settings, prerequisites: missingAll)
        #expect(partial.missingPermissions == [.accessibility])

        let readyAll = FeaturePrerequisites(
            hasAccessibilityPermission: true,
            hasScreenRecordingPermission: true,
            hasRemindersPermission: true,
            hasCalendarsPermission: true
        )
        let gatedReady = EffectiveFeatures.evaluate(settings: settings, prerequisites: readyAll)
        #expect(gatedReady.selectionCapture.isActive)
        #expect(gatedReady.selectionPopup.isAvailable && gatedReady.selectionPopup.isActive)
        #expect(gatedReady.screenshot.isAvailable && !gatedReady.screenshot.isActive)
        #expect(gatedReady.reminders.isAvailable && gatedReady.reminders.isActive)
        #expect(gatedReady.calendar.isAvailable && gatedReady.calendar.isActive)
        #expect(gatedReady.notes.isAvailable && gatedReady.notes.isActive)
        #expect(gatedReady.shortcuts.isAvailable && gatedReady.shortcuts.isActive)
        #expect(gatedReady.systemControl.isAvailable && gatedReady.systemControl.isActive)

        settings.enableSelectionPopup = false
        settings.enableReminders = false
        settings.enableNotes = false
        settings.enableSystemControl = false
        let persistedPopupOff = try JSONDecoder().decode(FeatureSettings.self, from: JSONEncoder().encode(settings))
        #expect(persistedPopupOff.enableSelectionPopup == false)
        let splitOff = EffectiveFeatures.evaluate(settings: persistedPopupOff, prerequisites: readyAll)
        #expect(splitOff.selectionPopup.isAvailable && !splitOff.selectionPopup.isActive)
        #expect(splitOff.reminders.isAvailable && !splitOff.reminders.isActive)
        #expect(splitOff.calendar.isAvailable && splitOff.calendar.isActive)
        #expect(splitOff.notes.isAvailable && !splitOff.notes.isActive)
        #expect(splitOff.shortcuts.isAvailable && splitOff.shortcuts.isActive)
        #expect(splitOff.systemControl.isAvailable && !splitOff.systemControl.isActive)
    }

    @Test("@ 菜单能力项：当前 Bot 关了 Apple 服务或记忆时不列出对应能力")
    func mentionCatalogHidesToolsOfDisabledGroups() {
        func refs(_ groups: Set<BotToolGroup>) -> Set<String> {
            Set(MentionParser.buildCatalog(settings: FeatureSettings(), skills: [], botCandidates: [], disabledToolGroups: groups).map(\.referenceName))
        }
        #expect(refs([]) == ["reminders", "calendar", "notes", "shortcuts", "memory"])
        #expect(refs([.appleServices]) == ["memory"])
        #expect(refs([.memory]) == ["reminders", "calendar", "notes", "shortcuts"])
    }

    @Test("MentionParser 解析 @ 查询并按 Bot、能力、技能组织候选（过滤内部技能）")
    func mentionParserAndCatalog() {
        #expect(MentionParser.activeQuery(in: "帮我查 @日")?.query == "日")
        #expect(MentionParser.activeQuery(in: "email@example.com") == nil)
        #expect(MentionParser.activeQuery(in: "@日历 好了") == nil)
        #expect(MentionParser.activeQuery(in: "@")?.query == "")

        let catalog = MentionParser.buildCatalog(
            settings: FeatureSettings(),
            skills: ["lulubot-inbox", "rex"],
            extraTools: ["linear"],
            bots: [("Writer", "润色稿件")]
        )
        // 5 项内置能力（提醒事项/日历/备忘录/快捷指令/记忆）+ 1 扩展工具 + 1 用户技能（过滤 lulubot-inbox）+ 1 Bot = 8
        #expect(catalog.count == 8)
        #expect(!catalog.contains { $0.title == "lulubot-inbox" })
        // 分组顺序：Bot → 能力 → 技能
        let order = catalog.map(\.category)
        #expect(order == [.bot, .tool, .tool, .tool, .tool, .tool, .tool, .skill])
        #expect(catalog.first?.referenceName == "Writer")
        #expect(MentionParser.filter(catalog, query: "rex").map(\.title) == ["rex"])
        #expect(MentionParser.filter(catalog, query: "日程").map(\.referenceName) == ["calendar"])
        #expect(MentionParser.filter(catalog, query: "提醒").map(\.referenceName) == ["reminders"])
        #expect(MentionParser.filter(catalog, query: "mem").map(\.referenceName) == ["memory"])

        // 内联 @ 引用解析（支持当前语言名称、英文标识与去重，忽略邮箱）；名称随系统语言变化，从目录里取
        let title = { (ref: String) in catalog.first { $0.referenceName == ref }?.title ?? ref }
        let extracted = MentionParser.extractMentions(
            in: "用 @\(title("memory")) 和 @\(title("calendar")) 查一下 test@example.com，再找 @Writer 和 @Writer",
            catalog: catalog
        )
        #expect(extracted.map(\.referenceName) == ["memory", "calendar", "Writer"])

        // 单独关闭部分 Apple 能力开关后，仅隐藏对应项，其余能力与记忆保留
        var partialDisabled = FeatureSettings()
        partialDisabled.enableReminders = false
        partialDisabled.enableNotes = false
        let disabledCatalog = MentionParser.buildCatalog(
            settings: partialDisabled,
            skills: ["lulubot-inbox", "rex"],
            extraTools: ["linear"],
            bots: [("Writer", "润色稿件")]
        )
        let disabledRefs = Set(disabledCatalog.map(\.referenceName))
        #expect(!disabledRefs.contains("reminders"))
        #expect(disabledRefs.contains("calendar"))
        #expect(!disabledRefs.contains("notes"))
        #expect(disabledRefs.contains("shortcuts"))
        #expect(disabledRefs.contains("memory"))
    }

    @Test("MessageSegment 与 InlineToken 持久化并自动重映射临时附件路径")
    func inlineTokenPersistenceAndPathRemapping() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lulubot-segments-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = BotStore(rootURL: dir)
        try store.bootstrap()
        let bot = Bot(name: "Tester", agentId: "claude-code", workspacePath: dir.appendingPathComponent("bot").path)
        try store.upsertBot(bot)

        let tempShot = dir.appendingPathComponent("temp-shot.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: tempShot)

        let shotToken = InlineToken(
            kind: .screenshot,
            title: "框选截图",
            symbol: "crop",
            openPathOrURL: tempShot.path,
            contextKey: "screenshot"
        )
        let toolToken = InlineToken(
            kind: .tool,
            title: "memory",
            symbol: "wrench.and.screwdriver",
            referenceName: "memory"
        )
        let segments: [MessageSegment] = [
            .text("帮我看看 "),
            .token(shotToken),
            .text(" 并用 "),
            .token(toolToken),
            .text(" 记录")
        ]
        #expect(segments.plainText == "帮我看看 @框选截图 并用 @memory 记录")

        let task = try store.writeInboxBundle(
            for: bot,
            prompt: "[使用工具 memory] \(segments.plainText)",
            displayPrompt: segments.plainText,
            segments: segments,
            context: ContextEnvelope(screenshotTempPath: tempShot.path)
        )

        let reloaded = store.loadTasks().first { $0.id == task.id }
        let savedTokens = reloaded?.segments?.inlineTokens ?? []
        #expect(savedTokens.count == 2)
        // 临时截图路径应已重映射为 inbox 目录下的持久化文件
        #expect(savedTokens.first?.openPathOrURL?.hasSuffix("/screenshot.png") == true)
        #expect(savedTokens.first?.openPathOrURL != tempShot.path)
        #expect(savedTokens.last?.referenceName == "memory")
    }

    @Test("ProcessRunner 在大输出下不死锁且超时后自动终止")
    func processRunnerDrainsAndTimesOut() throws {
        let output = try ProcessRunner.run(
            executable: "/bin/sh",
            arguments: ["-c", "head -c 300000 /dev/zero | tr '\\0' 'a'"],
            timeout: 10
        )
        #expect(output.count == 300_000)

        let start = Date()
        #expect(throws: RuntimeExecutionError.self) {
            try ProcessRunner.run(executable: "/bin/sleep", arguments: ["5"], timeout: 0.5)
        }
        #expect(Date().timeIntervalSince(start) < 3)
    }

    @Test("@ 菜单选择跳过不可用项：从起点按方向循环找第一个可用项，全部不可用返回 nil，且 extractMentions 跳过禁用项")
    func mentionSelectionSkipsUnavailable() {
        func item(_ id: String, _ available: Bool, disabledReason: String? = nil) -> MentionItem {
            MentionItem(id: id, category: .bot, title: id, subtitle: "", symbol: "", referenceName: id, isAvailable: available, disabledReason: disabledReason)
        }
        let disabledByReason = item("disabled", true, disabledReason: "未开启协作")
        #expect(disabledByReason.isDisabled)
        #expect(!disabledByReason.isAvailable)
        #expect(disabledByReason.disabledReason == "未开启协作")

        let items = [item("a", false), item("b", true), disabledByReason, item("d", true)]
        #expect(items.availableMentionIndex(from: 0, step: 1) == 1)
        #expect(items.availableMentionIndex(from: 1, step: 1) == 1)
        #expect(items.availableMentionIndex(from: 2, step: 1) == 3)
        #expect(items.availableMentionIndex(from: 4, step: 1) == 1)
        #expect(items.availableMentionIndex(from: 0, step: -1) == 3)
        #expect(items.availableMentionIndex(from: 2, step: -1) == 1)
        #expect([disabledByReason].availableMentionIndex(from: 0, step: 1) == nil)
        #expect([MentionItem]().availableMentionIndex(from: 0, step: 1) == nil)

        // 文本中手动 @ 禁用 Bot 时不会被 extractMentions 当作可用协作引用提取
        let extracted = MentionParser.extractMentions(in: "问问 @b 和 @disabled", catalog: items)
        #expect(extracted.map(\.referenceName) == ["b"])
    }

    @Test("KeyboardShortcutMatcher 统一处理 ⌃N/⌃P 导航、⌃J/⌃W/⌃U 编辑、⌘U/⌘K/⌘L/⌘./⌘W 窗口快捷键与中文标点")
    func keyboardShortcutGovernance() {
        let K = KeyboardShortcutMatcher.KeyCode.self

        // 列表导航：方向键 + macOS ⌃P / ⌃N / ⌃[ + Return / Tab / ←→
        #expect(KeyboardShortcutMatcher.listNavigation(keyCode: K.upArrow, characters: nil, modifiers: []) == .moveUp)
        #expect(KeyboardShortcutMatcher.listNavigation(keyCode: K.downArrow, characters: nil, modifiers: []) == .moveDown)
        #expect(KeyboardShortcutMatcher.listNavigation(keyCode: K.ansiP, characters: "p", modifiers: .control) == .moveUp)
        #expect(KeyboardShortcutMatcher.listNavigation(keyCode: K.ansiN, characters: "n", modifiers: .control) == .moveDown)
        #expect(KeyboardShortcutMatcher.listNavigation(keyCode: K.ansiLeftBracket, characters: "[", modifiers: .control) == .cancel)
        #expect(KeyboardShortcutMatcher.listNavigation(keyCode: K.ansiLeftBracket, characters: "【", modifiers: .control) == .cancel)
        #expect(KeyboardShortcutMatcher.listNavigation(keyCode: K.tab, characters: "\t", modifiers: [], acceptTab: true) == .confirm)
        #expect(KeyboardShortcutMatcher.listNavigation(keyCode: K.tab, characters: "\t", modifiers: [], acceptTab: false) == nil)
        #expect(KeyboardShortcutMatcher.listNavigation(keyCode: K.rightArrow, characters: nil, modifiers: [], acceptHorizontal: true) == .expand)
        #expect(KeyboardShortcutMatcher.listNavigation(keyCode: K.leftArrow, characters: nil, modifiers: [], acceptHorizontal: true) == .collapse)
        // 不误触发带其他修饰键的组合
        #expect(KeyboardShortcutMatcher.listNavigation(keyCode: K.ansiN, characters: "n", modifiers: .command) == nil)
        #expect(KeyboardShortcutMatcher.listNavigation(keyCode: K.ansiP, characters: "p", modifiers: [.control, .shift]) == nil)

        // 输入框标准编辑控制键：⌃J 换行、⌃W 删词、⌃U 删至行首
        #expect(KeyboardShortcutMatcher.composerEditAction(keyCode: K.ansiJ, characters: "j", modifiers: .control) == .insertNewline)
        #expect(KeyboardShortcutMatcher.composerEditAction(keyCode: K.ansiW, characters: "w", modifiers: .control) == .deleteWordBackward)
        #expect(KeyboardShortcutMatcher.composerEditAction(keyCode: K.ansiU, characters: "u", modifiers: .control) == .deleteToBeginningOfLine)
        #expect(KeyboardShortcutMatcher.composerEditAction(keyCode: K.ansiU, characters: "u", modifiers: .command) == nil)

        // 应用内窗口快捷键（含中文全角标点兼容）
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.ansiU, characters: "u", modifiers: .command, scope: .mainChat) == .toggleAddMenu)
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.ansiU, characters: "u", modifiers: .command, scope: .standaloneBot) == .toggleAddMenu)
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.ansiU, characters: "u", modifiers: .command, scope: .settings) == nil)
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.ansiSlash, characters: "/", modifiers: .command, scope: .mainChat) == .showShortcuts)
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.ansiSlash, characters: "、", modifiers: .command, scope: .standaloneBot) == .showShortcuts)
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.ansiO, characters: "o", modifiers: [.command, .option], scope: .mainChat) == .togglePopoutWindow)
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.ansiO, characters: "o", modifiers: [.command, .option], scope: .standaloneBot) == .togglePopoutWindow)
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.ansiT, characters: "t", modifiers: [.command, .option], scope: .mainChat) == .openInTerminal)
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.ansiT, characters: "t", modifiers: .command, scope: .mainChat) == nil)
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.ansiR, characters: "r", modifiers: [.command, .option], scope: .standaloneBot) == .openInRex)
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.ansiR, characters: "®", modifiers: [.command, .option], scope: .mainChat) == .openInRex)
        // 有 Rex 时仅展示 Rex 入口（不重复展示终端项）；未安装 Rex 时仅展示终端入口
        let botItems = KeyboardShortcutMatcher.referenceSections(quickEntryDisplay: "⌥Space").first { $0.id == "bot-actions" }?.items ?? []
        #expect(!botItems.contains { $0.id == "finder" })
        #expect(!botItems.contains { $0.id == "terminal" })
        #expect(botItems.first { $0.id == "rex" }?.shortcuts == ["⌥⌘R"])
        // 未安装 Rex：不出现 Rex 入口，⌥⌘R 回退终端并标注在终端项上
        let noRexItems = KeyboardShortcutMatcher.referenceSections(quickEntryDisplay: "⌥Space", rexInstalled: false)
            .first { $0.id == "bot-actions" }?.items ?? []
        #expect(!noRexItems.contains { $0.id == "rex" })
        #expect(noRexItems.first { $0.id == "terminal" }?.shortcuts == ["⌥⌘T", "⌥⌘R"])
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.ansiR, characters: "r", modifiers: [.command, .option], scope: .settings) == nil)
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.ansiN, characters: "n", modifiers: [.command, .option], scope: .mainChat) == .newTopic)
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.ansiN, characters: "n", modifiers: [.command, .option], scope: .standaloneBot) == .newTopic)
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.ansiN, characters: "n", modifiers: [.command, .option], scope: .settings) == nil)
        #expect(KeyboardShortcutMatcher.appAction(keyCode: 40, characters: "k", modifiers: .command, scope: .standaloneBot) == .toggleMoreMenu)
        // ⌥⌘P 置顶 / 取消置顶：只作用于独立 Bot 窗口，主窗口与设置中不响应
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.ansiP, characters: "p", modifiers: [.command, .option], scope: .standaloneBot) == .toggleWindowPin)
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.ansiP, characters: "π", modifiers: [.command, .option], scope: .standaloneBot) == .toggleWindowPin)
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.ansiP, characters: "p", modifiers: [.command, .option], scope: .mainChat) == nil)
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.ansiP, characters: "p", modifiers: [.command, .option], scope: .settings) == nil)
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.ansiP, characters: "p", modifiers: .command, scope: .standaloneBot) == nil)
        #expect(KeyboardShortcutMatcher.appAction(keyCode: 37, characters: "l", modifiers: .command, scope: .mainChat) == .focusComposer)
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.ansiPeriod, characters: "。", modifiers: .command, scope: .mainChat) == .stopRunningTask)
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.ansiComma, characters: "，", modifiers: .command, scope: .other) == .openSettings)
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.ansiW, characters: "w", modifiers: .command, scope: .settings) == .closeWindow)
        #expect(KeyboardShortcutMatcher.appAction(keyCode: 12, characters: "q", modifiers: .command, scope: .mainChat) == .quitApp)
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.tab, characters: "\t", modifiers: .control, scope: .mainChat) == .selectNextBot)
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.tab, characters: "\t", modifiers: [.control, .shift], scope: .mainChat) == .selectPreviousBot)
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.ansiLeftBracket, characters: "【", modifiers: [.command, .shift], scope: .mainChat) == .selectPreviousBot)
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.ansiRightBracket, characters: "】", modifiers: [.command, .shift], scope: .mainChat) == .selectNextBot)
        #expect(KeyboardShortcutMatcher.appAction(keyCode: 18, characters: "1", modifiers: .command, scope: .mainChat) == .selectBotIndex(0))
        #expect(KeyboardShortcutMatcher.appAction(keyCode: 20, characters: "3", modifiers: .command, scope: .settings) == .selectSettingsTab(2))
        #expect(KeyboardShortcutMatcher.appAction(keyCode: 21, characters: "4", modifiers: .command, scope: .settings) == nil)
    }

    @Test("多模态文件分类、Markdown 独立图片块解析与本地媒体引用提取")
    func multimodalMediaClassificationAndExtraction() throws {
        #expect(MediaFileClassifier.kind(forPath: "/tmp/photo.HEIC") == .image)
        #expect(MediaFileClassifier.kind(forPath: "/tmp/demo.mp4") == .video)
        #expect(MediaFileClassifier.kind(forPath: "/tmp/voice.m4a") == .audio)
        #expect(MediaFileClassifier.kind(forPath: "/tmp/report.pdf") == .file)

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lulubot-media-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let imgURL = dir.appendingPathComponent("chart.png")
        let videoURL = dir.appendingPathComponent("demo.mp4")
        let pdfURL = dir.appendingPathComponent("report.pdf")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: imgURL)
        try Data([0x00, 0x00, 0x00, 0x18]).write(to: videoURL)
        try Data("%PDF-1.4".utf8).write(to: pdfURL)

        let markdown = """
        这是结果图：

        ![趋势图](\(imgURL.path))

        完整演示见 [演示视频](\(videoURL.path))，报告已导出到 `\(pdfURL.path)`。
        """

        let blocks = MarkdownDocument.parse(markdown)
        let imageBlocks = blocks.compactMap { block -> (String, URL)? in
            if case .image(let alt, let url) = block { return (alt, url) }
            return nil
        }
        #expect(imageBlocks.count == 1)
        #expect(imageBlocks.first?.0 == "趋势图")
        #expect(imageBlocks.first?.1.standardizedFileURL == imgURL.standardizedFileURL)

        let extracted = MediaReferenceExtractor.extract(
            from: markdown,
            excludingURLs: Set(imageBlocks.map(\.1))
        )
        #expect(extracted.count == 2)
        #expect(extracted.first?.kind == .video)
        #expect(extracted.first?.title == "演示视频")
        #expect(extracted.last?.kind == .file)
        #expect(extracted.last?.title == "report.pdf")
    }

    @Test("正文已链接的普通文件不再生成底部文件卡片，媒体文件与未链接普通文件保留")
    func extractorSkipsInlineLinkedRegularFilesButKeepsMediaAndUnlinkedFiles() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lulubot-inline-file-dedup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let standaloneImgURL = dir.appendingPathComponent("standalone.png")
        let linkedImgURL = dir.appendingPathComponent("preview.png")
        let videoURL = dir.appendingPathComponent("demo.mp4")
        let audioURL = dir.appendingPathComponent("voice.m4a")
        let swiftURL = dir.appendingPathComponent("BotScheduleSectionView.swift")
        let pdfURL = dir.appendingPathComponent("report.pdf")
        let jsonURL = dir.appendingPathComponent("config.json")
        let notesURL = dir.appendingPathComponent("notes.md")
        let unlinkedFileURL = dir.appendingPathComponent("fallback.txt")

        for url in [standaloneImgURL, linkedImgURL, videoURL, audioURL, swiftURL, pdfURL, jsonURL, notesURL, unlinkedFileURL] {
            try Data("x".utf8).write(to: url)
        }

        let markdown = """
        ![独立图](\(standaloneImgURL.path))

        已修改 [BotScheduleSectionView.swift](\(swiftURL.path)) 与 `\(pdfURL.path)`，另见 file://\(jsonURL.path)。

        - 列表里引用了 `\(notesURL.path)`
        - 媒体预览：[截图](\(linkedImgURL.path))、[演示视频](\(videoURL.path))、`\(audioURL.path)`
        """

        let blocks = MarkdownDocument.parse(markdown)
        let inlineImageURLs = Set(ImagePixelSize.localImageURLs(in: blocks).map(\.standardizedFileURL))
        let linkedFileURLs = MarkdownDocument.linkedLocalFileURLs(in: blocks)

        // 正文已链接的普通文件（含列表内）与媒体文件均应被 linkedLocalFileURLs 收集
        #expect(linkedFileURLs.contains(swiftURL.standardizedFileURL))
        #expect(linkedFileURLs.contains(pdfURL.standardizedFileURL))
        #expect(linkedFileURLs.contains(jsonURL.standardizedFileURL))
        #expect(linkedFileURLs.contains(notesURL.standardizedFileURL))

        let extracted = MediaReferenceExtractor.extract(
            from: markdown,
            excludingURLs: inlineImageURLs,
            excludingLinkedFileURLs: linkedFileURLs
        )
        let extractedURLs = Set(extracted.map(\.url))

        // 独立图片与正文已链接的普通文件不重复生成底部卡片
        #expect(!extractedURLs.contains(standaloneImgURL.standardizedFileURL))
        #expect(!extractedURLs.contains(swiftURL.standardizedFileURL))
        #expect(!extractedURLs.contains(pdfURL.standardizedFileURL))
        #expect(!extractedURLs.contains(jsonURL.standardizedFileURL))
        #expect(!extractedURLs.contains(notesURL.standardizedFileURL))

        // 媒体文件（链接图、视频、音频）继续保留底部预览卡片
        #expect(extracted.count == 3)
        #expect(extracted.contains { $0.kind == .image && $0.url == linkedImgURL.standardizedFileURL })
        #expect(extracted.contains { $0.kind == .video && $0.url == videoURL.standardizedFileURL })
        #expect(extracted.contains { $0.kind == .audio && $0.url == audioURL.standardizedFileURL })

        // 未出现在正文链接中的普通文件（如未链接兜底或显式附件）仍保留 .file 卡片
        let fallbackMarkdown = "附件 `\(unlinkedFileURL.path)`"
        let fallbackExtracted = MediaReferenceExtractor.extract(
            from: fallbackMarkdown,
            excludingURLs: [],
            excludingLinkedFileURLs: linkedFileURLs
        )
        #expect(fallbackExtracted.count == 1)
        #expect(fallbackExtracted.first?.kind == .file)
        #expect(fallbackExtracted.first?.url == unlinkedFileURL.standardizedFileURL)
    }

    @Test("ProcessRunner：GCD 全局队列被占满时仍能读完输出并返回（不依赖全局队列调度读取）")
    func processRunnerSurvivesGlobalQueueStarvation() {
        // 用大量阻塞任务占满 GCD 全局并发队列的线程上限
        let release = DispatchSemaphore(value: 0)
        let blockers = 200
        for _ in 0..<blockers {
            DispatchQueue.global(qos: .utility).async { release.wait() }
        }
        defer { for _ in 0..<blockers { release.signal() } }

        let finished = DispatchSemaphore(value: 0)
        let output = OutputBox()
        Thread.detachNewThread {
            output.value = try? ProcessRunner.run(executable: "/bin/echo", arguments: ["hi"], timeout: 5)
            finished.signal()
        }
        #expect(finished.wait(timeout: .now() + 5) == .success)
        #expect(output.value?.trimmingCharacters(in: .whitespacesAndNewlines) == "hi")
    }

    @Test("Bot 名称转 slug：连续汉字拼成一个词，不按字拆开")
    func botNameSlug() {
        #expect("鹿鹿".luluBotSlug(fallback: "x") == "lulu")
        #expect("鹿鹿 助手".luluBotSlug(fallback: "x") == "lulu-zhushou")
        #expect("代码审查Bot".luluBotSlug(fallback: "x") == "daimashencha-bot")
        #expect("Code Review".luluBotSlug(fallback: "x") == "code-review")
        #expect("🤖".luluBotSlug(fallback: "x") == "x")
        #expect(Bot(name: "鹿鹿", agentId: "p", workspacePath: "/tmp/b").herdrSessionName == "bot-lulu")
    }

    @Test("鹿鹿角色头像：只有内置标识识别为角色头像")
    func luluAvatarRecognition() {
        func bot(_ avatar: String?) -> Bot { Bot(name: "B", agentId: "p", workspacePath: "/tmp/b", avatar: avatar) }
        #expect(bot(Bot.luluAvatar).usesLuluAvatar)
        #expect(!bot("/tmp/avatars/abc.png").usesLuluAvatar)
        #expect(!bot("🦌").usesLuluAvatar)
        #expect(!bot(nil).usesLuluAvatar)
    }

    @Test("多语言解析、品牌名各语言统一为 Lulu Bot、配置兼容解码")
    func localizationResolutionAndBilingualStrings() throws {
        let original = L10n.preferredLanguage
        defer { L10n.preferredLanguage = original }

        #expect(L10n.resolve(.system, systemLanguages: ["zh-Hans-CN", "en-US"]) == .zhHans)
        #expect(L10n.resolve(.system, systemLanguages: ["en-US", "zh-Hans-CN"]) == .en)
        #expect(L10n.resolve(.system, systemLanguages: ["ja-JP"]) == .en)
        #expect(L10n.resolve(.zhHans, systemLanguages: ["en-US"]) == .zhHans)
        #expect(L10n.resolve(.english, systemLanguages: ["zh-Hans-CN"]) == .en)

        L10n.preferredLanguage = .zhHans
        #expect(L10n.appName == "Lulu Bot")
        #expect(Bot.defaultLeadName == "Lulu")
        #expect(L("通用", "General") == "通用")
        #expect(SystemPermission.accessibility.title == "辅助功能")
        #expect(BotRuntimeState.working.title == "工作中")
        #expect(DispatchTask.localizedProactiveLabel("定时任务 · 早报") == "定时任务 · 早报")
        #expect(DispatchTask.localizedProactiveLabel("Scheduled Task · Daily") == "定时任务 · Daily")

        L10n.preferredLanguage = .english
        #expect(L10n.appName == "Lulu Bot")
        // 默认 Lead 名字：各语言都是 Lulu
        #expect(Bot.defaultLeadName == "Lulu")
        #expect(L("通用", "General") == "General")
        #expect(SystemPermission.accessibility.title == "Accessibility")
        #expect(BotRuntimeState.working.title == "Working")
        #expect(DispatchTask.localizedProactiveLabel("定时任务 · 早报") == "Scheduled Task · 早报")
        #expect(DispatchTask.localizedProactiveLabel("Scheduled Task · Daily") == "Scheduled Task · Daily")
        #expect(KeyboardShortcutMatcher.referenceSections(quickEntryDisplay: "⌥Space").first?.title == "Window & Global")

        // 旧版 features.json 未含 language 字段时应兼容默认 .system
        let legacyJSON = Data("{\"contextCapture\":true}".utf8)
        let decoded = try JSONDecoder().decode(FeatureSettings.self, from: legacyJSON)
        #expect(decoded.language == .system)

        var custom = FeatureSettings()
        custom.language = .english
        let encoded = try JSONEncoder().encode(custom)
        let roundtrip = try JSONDecoder().decode(FeatureSettings.self, from: encoded)
        #expect(roundtrip.language == .english)
    }

    @Test("引用回复 InlineToken 构造、标题单行截断与编解码")
    func quoteInlineTokenConstructionAndCodable() throws {
        // 短单行不截断
        let shortQuote = QuotedMessage(id: "quote-short", taskId: "task-1", text: "  已完成部署  ")
        let shortToken = InlineToken.fromQuote(shortQuote)
        #expect(shortToken.kind == .quote)
        #expect(InlineToken.quoteSymbol == "text.quote")
        #expect(shortToken.symbol == InlineToken.quoteSymbol)
        #expect(shortToken.title == "已完成部署")
        #expect(shortToken.detail == "已完成部署")
        #expect(shortToken.contextKey == "quote-short")
        #expect(shortToken.sourceTaskId == "task-1")
        #expect(shortToken.openURL == nil)
        #expect(!shortToken.isMediaAttachment)

        // 多行与超长正文应折叠空白并截断标题，detail 保留原文（受上限约束）
        let longText = "第一行说明\n   第二行是更详细的上下文内容需要被截断以防止胶囊过宽\n第三行"
        let longQuote = QuotedMessage(id: "quote-long", taskId: "task-2", text: longText)
        let longToken = InlineToken.fromQuote(longQuote)
        #expect(!longToken.title.contains("\n"))
        #expect(longToken.title.hasSuffix("…"))
        #expect(longToken.title.count == InlineToken.quoteTitleMaxLength + 1)
        #expect(longToken.detail == longText)
        #expect(longToken.sourceTaskId == "task-2")

        // 超长正文 detail 按 quoteDetailMaxLength 截断
        let hugeText = String(repeating: "测", count: InlineToken.quoteDetailMaxLength + 50)
        let hugeToken = InlineToken.fromQuote(QuotedMessage(id: "quote-huge", taskId: "task-3", text: hugeText))
        #expect(hugeToken.detail?.count == InlineToken.quoteDetailMaxLength)

        // 编解码往返与旧版 JSON 缺省 sourceTaskId 兼容
        let segments: [MessageSegment] = [.token(longToken), .text(" 帮我继续展开")]
        let data = try JSONEncoder().encode(segments)
        let decoded = try JSONDecoder().decode([MessageSegment].self, from: data)
        #expect(decoded == segments)
        #expect(decoded.inlineTokens.first?.sourceTaskId == "task-2")

        let legacyJSON = #"{"id":"tok-old","kind":"quote","title":"旧引用","symbol":"text.quote","contextKey":"quote-old"}"#.data(using: .utf8)!
        let legacyToken = try JSONDecoder().decode(InlineToken.self, from: legacyJSON)
        #expect(legacyToken.sourceTaskId == nil)
    }

    @Test("ContextEnvelope.quotedMessages 编解码、兼容旧 JSON、hasPayload 与 inbox 落盘")
    func contextEnvelopeQuotedMessagesCodableAndPayload() throws {
        var env = ContextEnvelope()
        #expect(!env.hasPayload)

        let q1 = QuotedMessage(id: "quote-a", taskId: "task-1", text: "第一条回复全文")
        let q2 = QuotedMessage(id: "quote-b", taskId: "task-2", text: "第二条回复全文")
        env.quotedMessages = [q1, q2]
        #expect(env.hasPayload)

        let encoded = try JSONEncoder().encode(env)
        let decoded = try JSONDecoder().decode(ContextEnvelope.self, from: encoded)
        #expect(decoded.quotedMessages == [q1, q2])
        #expect(decoded.hasPayload)

        // 旧版 context.json 不含 quotedMessages 字段时可缺省解码为空数组
        let legacyJSON = Data("{\"capturedAt\":0,\"attachments\":[]}".utf8)
        let legacyDecoded = try JSONDecoder().decode(ContextEnvelope.self, from: legacyJSON)
        #expect(legacyDecoded.quotedMessages.isEmpty)
        #expect(!legacyDecoded.hasPayload)

        // 落盘到 inbox/<id>/context.json 后可读回完整引用
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BotStore(rootURL: root)
        try store.bootstrap()
        let bot = Bot(name: "Demo", agentId: ExternalAgent.agy.id, workspacePath: root.appendingPathComponent("bots/demo").path)
        let task = try store.writeInboxBundle(
            for: bot,
            prompt: "@第一条回复全文 展开讲讲",
            displayPrompt: "@第一条回复全文 展开讲讲",
            segments: [.token(InlineToken.fromQuote(q1)), .text(" 展开讲讲")],
            context: env
        )
        let reloaded = try #require(task.loadContext())
        #expect(reloaded.quotedMessages == [q1, q2])
        #expect(reloaded.hasPayload)
    }

    @Test("删除草稿中的引用胶囊时同步清理 ContextEnvelope.quotedMessages")
    func contextEnvelopePruneRemovesDeletedQuotes() {
        let q1 = QuotedMessage(id: "quote-1", taskId: "task-1", text: "回复一")
        let q2 = QuotedMessage(id: "quote-2", taskId: "task-2", text: "回复二")
        let attachment = ContextAttachment(id: "att-1", kind: .file, displayName: "a.txt", pathOrURL: "/tmp/a.txt")
        var env = ContextEnvelope(
            selectedText: "选中内容",
            attachments: [attachment],
            quotedMessages: [q1, q2]
        )

        // 保留全部键时无变动
        let unchanged = env.prune(keeping: ["selection", "att-1", "quote-1", "quote-2"])
        #expect(!unchanged)
        #expect(env.quotedMessages == [q1, q2])

        // 删掉 quote-1 对应的胶囊后只移除 quote-1，保留 quote-2 与其他上下文
        let removedOne = env.prune(keeping: ["selection", "att-1", "quote-2"])
        #expect(removedOne)
        #expect(env.quotedMessages == [q2])
        #expect(env.selectedText == "选中内容")
        #expect(env.attachments == [attachment])

        // 全部胶囊删空后所有载荷清空，hasPayload 为 false
        let removedAll = env.prune(keeping: [])
        #expect(removedAll)
        #expect(env.quotedMessages.isEmpty)
        #expect(env.selectedText == nil)
        #expect(env.attachments.isEmpty)
        #expect(!env.hasPayload)
    }

    @Test("状态合并忽略 agy 的 OSC 7501 会话标题文案，保留工具动作与 Claude Code 自报文案")
    func runtimeStatusResolvingIgnoresAgySessionTitleMessage() {
        let now = Date()
        let agyReported = BotRuntimeStatus(state: .working, message: "Simple Greeting")

        // agy 无钩子活动时：保留 working 状态，但不露出旧会话标题
        let agyNoActivity = agyReported.resolving(
            hasPendingTasks: true,
            agentIntegration: .agy,
            agentName: ExternalAgent.agy.name,
            activity: nil,
            now: now
        )
        #expect(agyNoActivity.state == .working)
        #expect(agyNoActivity.message == nil)

        // agy 处于钩子思考态时：展示本地思考文案而非 "Simple Greeting"
        let thinkingActivity = BotActivity(botId: "bot-agy", kind: .thinking, updatedAt: now)
        let agyThinking = agyReported.resolving(
            hasPendingTasks: true,
            agentIntegration: .agy,
            agentName: ExternalAgent.agy.name,
            activity: thinkingActivity,
            now: now
        )
        #expect(agyThinking.state == .working)
        #expect(agyThinking.message == thinkingActivity.localizedMessage)
        #expect(agyThinking.message != "Simple Greeting")

        // agy 工具调用阶段：照常展示具体工具动作
        let toolActivity = BotActivity(botId: "bot-agy", kind: .readingFile, detail: "AppState.swift", updatedAt: now)
        let agyTool = agyReported.resolving(
            hasPendingTasks: true,
            agentIntegration: .agy,
            agentName: ExternalAgent.agy.name,
            activity: toolActivity,
            now: now
        )
        #expect(agyTool.state == .working)
        #expect(agyTool.message == toolActivity.localizedMessage)

        // agy 无进行中任务但处于 working 时：同样不露出旧会话标题，保留 working 状态
        let agyWorkingWithoutPending = agyReported.resolving(
            hasPendingTasks: false,
            agentIntegration: .agy,
            agentName: ExternalAgent.agy.name,
            activity: nil,
            now: now
        )
        #expect(agyWorkingWithoutPending.state == .working)
        #expect(agyWorkingWithoutPending.message == nil)

        // claude-code 仍保留其 OSC 7501 status.msg（思考态与无活动时不丢失）
        let claudeReported = BotRuntimeStatus(state: .working, message: "Analyzing architecture")
        let claudeNoActivity = claudeReported.resolving(
            hasPendingTasks: true,
            agentIntegration: .claudeCode,
            agentName: ExternalAgent.claudeCode.name,
            activity: nil,
            now: now
        )
        #expect(claudeNoActivity.state == .working)
        #expect(claudeNoActivity.message == "Analyzing architecture")

        let claudeThinking = claudeReported.resolving(
            hasPendingTasks: true,
            agentIntegration: .claudeCode,
            agentName: ExternalAgent.claudeCode.name,
            activity: thinkingActivity,
            now: now
        )
        #expect(claudeThinking.state == .working)
        #expect(claudeThinking.message == "Analyzing architecture")
    }
}

/// 跨线程传递结果
private final class OutputBox: @unchecked Sendable {
    var value: String?
}
