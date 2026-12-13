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

    @Test("MessageAttachments 判空与清理动作")
    func attachmentsEmptinessLifecycle() {
        var env = MessageAttachments(appName: "Safari", windowTitle: "GitHub")
        // 仅有窗口元信息时视作没有附件
        #expect(env.isEmpty)

        env.selectedText = "herdr-core"
        #expect(!env.isEmpty)
        env.clearSelection()
        #expect(env.isEmpty)
        #expect(env.appName == nil)

        env.screenshotPath = "/tmp/shot.png"
        #expect(!env.isEmpty)
        env.clearScreenshot()
        #expect(env.isEmpty)
    }

    @Test("writeTask 拷贝截图与临时附件到 inbox，附件记在任务上，不写 context.json / prompt.md")
    func attachmentsPersistence() throws {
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

        let attachments = MessageAttachments(
            appName: "Finder",
            selectedText: "测试选中",
            screenshotPath: fakeShot.path,
            items: [
                AttachmentItem(
                    kind: .image,
                    displayName: "剪贴板图片",
                    pathOrURL: fakePasted.path,
                    isTemporary: true
                )
            ]
        )

        let task = try store.writeTask(for: bot, prompt: "[使用技能 x] 帮我总结", displayPrompt: "帮我总结", attachments: attachments)
        #expect(task.userFacingPrompt == "帮我总结")
        // 附件随任务记录持久化，路径改为 inbox 下的副本
        let reloaded = try #require(store.loadTasks().first { $0.id == task.id }?.attachments)
        let inboxDir = workspace.appendingPathComponent("inbox/\(task.id)").path
        #expect(reloaded.selectedText == "测试选中")
        #expect(reloaded.screenshotPath == "\(inboxDir)/screenshot.png")
        #expect(reloaded.items.map(\.pathOrURL) == ["\(inboxDir)/attachments/pasted.png"])
        let fm = FileManager.default
        #expect(fm.fileExists(atPath: "\(inboxDir)/screenshot.png"))
        #expect(fm.fileExists(atPath: "\(inboxDir)/attachments/pasted.png"))
        #expect(!fm.fileExists(atPath: "\(inboxDir)/context.json"))
        #expect(!fm.fileExists(atPath: "\(inboxDir)/prompt.md"))

        // 没有附件的消息不建 inbox 目录，任务上也不记附件
        let plain = try store.writeTask(for: bot, prompt: "你好")
        #expect(plain.attachments == nil)
        #expect(!fm.fileExists(atPath: workspace.appendingPathComponent("inbox/\(plain.id)").path))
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
            attachmentKey: "screenshot"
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

        let task = try store.writeTask(
            for: bot,
            prompt: "[使用工具 memory] \(segments.plainText)",
            displayPrompt: segments.plainText,
            segments: segments,
            attachments: MessageAttachments(screenshotPath: tempShot.path)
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
        // ⌥⌘T 统一为「打开会话终端」：按 Rex 安装情况路由，两个窗口都响应
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.ansiT, characters: "t", modifiers: [.command, .option], scope: .mainChat) == .openSessionTerminal)
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.ansiT, characters: "t", modifiers: [.command, .option], scope: .standaloneBot) == .openSessionTerminal)
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.ansiT, characters: "t", modifiers: .command, scope: .mainChat) == nil)
        // ⌥⌘R 已移除，不再匹配
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.ansiR, characters: "r", modifiers: [.command, .option], scope: .standaloneBot) == nil)
        #expect(KeyboardShortcutMatcher.appAction(keyCode: K.ansiR, characters: "®", modifiers: [.command, .option], scope: .mainChat) == nil)
        // 有 Rex 时仅展示 Rex 入口（不重复展示终端项）；未安装 Rex 时仅展示终端入口
        let botItems = KeyboardShortcutMatcher.referenceSections(quickEntryDisplay: "⌥Space").first { $0.id == "bot-actions" }?.items ?? []
        #expect(!botItems.contains { $0.id == "finder" })
        #expect(!botItems.contains { $0.id == "terminal" })
        #expect(botItems.first { $0.id == "rex" }?.shortcuts == ["⌥⌘T"])
        // 未安装 Rex：不出现 Rex 入口，终端入口同样只标注 ⌥⌘T
        let noRexItems = KeyboardShortcutMatcher.referenceSections(quickEntryDisplay: "⌥Space", rexInstalled: false)
            .first { $0.id == "bot-actions" }?.items ?? []
        #expect(!noRexItems.contains { $0.id == "rex" })
        #expect(noRexItems.first { $0.id == "terminal" }?.shortcuts == ["⌥⌘T"])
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

    @Test("输入框右侧按钮形态：发送中优先，其次停止/发送，空内容且语音可用时显示语音，否则灰色箭头")
    func composerActionKindResolution() {
        // 发送中优先于其它状态
        #expect(ComposerActionResolver.kind(canSubmit: false, canStop: false, isSending: true, canTranscribeVoice: true) == .sending)
        // 草稿为空且有进行中任务：停止按钮
        #expect(ComposerActionResolver.kind(canSubmit: false, canStop: true, isSending: false, canTranscribeVoice: true) == .stop)
        // 有内容时始终是发送按钮，即使语音可用
        #expect(ComposerActionResolver.kind(canSubmit: true, canStop: true, isSending: false, canTranscribeVoice: true) == .send)
        #expect(ComposerActionResolver.kind(canSubmit: true, canStop: false, isSending: false, canTranscribeVoice: false) == .send)
        // 空内容、无任务、未发送且语音可用：语音按钮
        #expect(ComposerActionResolver.kind(canSubmit: false, canStop: false, isSending: false, canTranscribeVoice: true) == .voice)
        // 语音不可用：保持灰色禁用箭头
        #expect(ComposerActionResolver.kind(canSubmit: false, canStop: false, isSending: false, canTranscribeVoice: false) == .disabled)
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
        #expect(shortToken.attachmentKey == "quote-short")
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

        let legacyJSON = #"{"id":"tok-old","kind":"quote","title":"旧引用","symbol":"text.quote","attachmentKey":"quote-old"}"#.data(using: .utf8)!
        let legacyToken = try JSONDecoder().decode(InlineToken.self, from: legacyJSON)
        #expect(legacyToken.sourceTaskId == nil)
    }

    @Test("引用随任务记录持久化")
    func quotedMessagesPersistOnTask() throws {
        let q1 = QuotedMessage(id: "quote-a", taskId: "task-1", text: "第一条回复全文")
        let q2 = QuotedMessage(id: "quote-b", taskId: "task-2", text: "第二条回复全文")
        let env = MessageAttachments(quotedMessages: [q1, q2])
        #expect(!env.isEmpty)

        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BotStore(rootURL: root)
        try store.bootstrap()
        let bot = Bot(name: "Demo", agentId: ExternalAgent.agy.id, workspacePath: root.appendingPathComponent("bots/demo").path)
        let task = try store.writeTask(
            for: bot,
            prompt: "@第一条回复全文 展开讲讲",
            displayPrompt: "@第一条回复全文 展开讲讲",
            segments: [.token(InlineToken.fromQuote(q1)), .text(" 展开讲讲")],
            attachments: env
        )
        #expect(store.loadTasks().first { $0.id == task.id }?.attachments?.quotedMessages == [q1, q2])
        // 只有引用、没有文件时不建 inbox 目录
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("bots/demo/inbox/\(task.id)").path))
    }

    @Test("删除草稿中的引用胶囊时同步清理 MessageAttachments.quotedMessages")
    func attachmentsPruneRemovesDeletedQuotes() {
        let q1 = QuotedMessage(id: "quote-1", taskId: "task-1", text: "回复一")
        let q2 = QuotedMessage(id: "quote-2", taskId: "task-2", text: "回复二")
        let attachment = AttachmentItem(id: "att-1", kind: .file, displayName: "a.txt", pathOrURL: "/tmp/a.txt")
        var env = MessageAttachments(
            selectedText: "选中内容",
            items: [attachment],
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
        #expect(env.items == [attachment])

        // 全部胶囊删空后所有附件清空
        let removedAll = env.prune(keeping: [])
        #expect(removedAll)
        #expect(env.quotedMessages.isEmpty)
        #expect(env.selectedText == nil)
        #expect(env.items.isEmpty)
        #expect(env.isEmpty)
    }

    @Test("状态合并忽略 agy 与 Pi 的 OSC 7501 会话标题文案，保留工具动作与 Claude Code / Codex 自报文案")
    func runtimeStatusResolvingIgnoresAgySessionTitleMessage() {
        let now = Date()
        let agyReported = BotRuntimeStatus(state: .working, message: "Simple Greeting")

        // agy 与 pi 无钩子活动时：保留 working 状态，但不露出旧会话标题
        for (integration, name) in [(AgentIntegration.agy, ExternalAgent.agy.name), (.pi, ExternalAgent.pi.name)] {
            let noActivity = agyReported.resolving(
                hasPendingTasks: true,
                agentIntegration: integration,
                agentName: name,
                activity: nil,
                now: now
            )
            #expect(noActivity.state == .working)
            #expect(noActivity.message == nil)

            // 处于钩子思考态时：展示本地思考文案而非 "Simple Greeting"
            let thinkingActivity = BotActivity(botId: "bot-\(integration.rawValue)", kind: .thinking, updatedAt: now)
            let thinking = agyReported.resolving(
                hasPendingTasks: true,
                agentIntegration: integration,
                agentName: name,
                activity: thinkingActivity,
                now: now
            )
            #expect(thinking.state == .working)
            #expect(thinking.message == thinkingActivity.localizedMessage)
            #expect(thinking.message != "Simple Greeting")

            // 工具调用阶段：照常展示具体工具动作
            let toolActivity = BotActivity(botId: "bot-\(integration.rawValue)", kind: .readingFile, detail: "AppState.swift", updatedAt: now)
            let tool = agyReported.resolving(
                hasPendingTasks: true,
                agentIntegration: integration,
                agentName: name,
                activity: toolActivity,
                now: now
            )
            #expect(tool.state == .working)
            #expect(tool.message == toolActivity.localizedMessage)

            // 无进行中任务但处于 working 时：同样不露出旧会话标题，保留 working 状态
            let workingWithoutPending = agyReported.resolving(
                hasPendingTasks: false,
                agentIntegration: integration,
                agentName: name,
                activity: nil,
                now: now
            )
            #expect(workingWithoutPending.state == .working)
            #expect(workingWithoutPending.message == nil)
        }

        // claude-code 与 codex 在无钩子活动或初始思考态时保留 herdr 主动上报的 status.msg（优先级 2）
        let reported = BotRuntimeStatus(state: .working, message: "Analyzing architecture")
        let initialThinking = BotActivity(botId: "bot-agent", kind: .thinking, updatedAt: now)
        for (integration, name) in [(AgentIntegration.claudeCode, ExternalAgent.claudeCode.name), (.codex, ExternalAgent.codex.name)] {
            let noActivity = reported.resolving(
                hasPendingTasks: true,
                agentIntegration: integration,
                agentName: name,
                activity: nil,
                now: now
            )
            #expect(noActivity.state == .working)
            #expect(noActivity.message == "Analyzing architecture")

            let thinking = reported.resolving(
                hasPendingTasks: true,
                agentIntegration: integration,
                agentName: name,
                activity: initialThinking,
                now: now
            )
            #expect(thinking.state == .working)
            #expect(thinking.message == "Analyzing architecture")
        }
    }

    @Test("状态优先级：Hook 工具动作 > 新鲜 herdr 上报状态 / 前台命令 > 思考中，并防止陈旧轮询文案顶回")
    func runtimeStatusPrefersFreshActivityOverStaleReportedMessage() {
        let now = Date()
        // herdr 轮询仍停在上一条慢命令上（无 statusSince 或 statusSince <= activity.updatedAt）
        let staleReportedNoTimestamp = BotRuntimeStatus(state: .working, message: "运行 rtk git status")
        let staleReportedOldTimestamp = BotRuntimeStatus(
            state: .working,
            message: "运行 rtk git status",
            statusSince: now.addingTimeInterval(-2)
        )
        // 钩子已上报「运行 rtk git diff」结束，处于最短展示时长内
        let thinking = BotActivity(
            botId: "bot-claude",
            kind: .thinking,
            step: 3,
            previousKind: .runningCommand,
            previousDetail: "rtk git diff",
            updatedAt: now
        )
        let afterHoldTime = now.addingTimeInterval(BotActivityBridge.minimumToolDisplaySeconds + 0.1)

        // 优先级 1：1.2s 保留期内展示 Hook 上一步工具文案，即使 herdr 有新文案也不覆盖
        let freshReported = BotRuntimeStatus(
            state: .working,
            message: "Synthesizing answer",
            statusSince: now.addingTimeInterval(0.5),
            foregroundCommand: "swift test"
        )
        let duringHold = freshReported.resolving(
            hasPendingTasks: true,
            agentIntegration: .claudeCode,
            agentName: ExternalAgent.claudeCode.name,
            activity: thinking,
            now: now
        )
        #expect(duringHold.message == BotActivity(botId: "bot-claude", kind: .runningCommand, detail: "rtk git diff", updatedAt: now).localizedMessage)

        // 最短展示时长结束后：陈旧的 herdr 文案（无时间戳或早于工具结束时间）不顶回旧命令，落回「思考中」
        for stale in [staleReportedNoTimestamp, staleReportedOldTimestamp] {
            let afterHoldStale = stale.resolving(
                hasPendingTasks: true,
                agentIntegration: .claudeCode,
                agentName: ExternalAgent.claudeCode.name,
                activity: thinking,
                now: afterHoldTime
            )
            #expect(afterHoldStale.message == BotActivity(botId: "bot-claude", kind: .thinking, updatedAt: now).localizedMessage)
        }

        // 最短展示时长结束后：晚于工具结束时间的 herdr 新上报状态（优先级 2）正常生效
        let afterHoldFresh = freshReported.resolving(
            hasPendingTasks: true,
            agentIntegration: .claudeCode,
            agentName: ExternalAgent.claudeCode.name,
            activity: thinking,
            now: afterHoldTime
        )
        #expect(afterHoldFresh.message == "Synthesizing answer")

        // 最短展示时长结束后：无有效 status.msg（如 agy 被过滤或陈旧被忽略）但有实时 foregroundCommand 时，置空 message 以回落到前台命令
        let agyWithForeground = BotRuntimeStatus(
            state: .working,
            message: "Simple Greeting",
            statusSince: now.addingTimeInterval(0.5),
            foregroundCommand: "swift build"
        )
        let agyAfterHold = agyWithForeground.resolving(
            hasPendingTasks: true,
            agentIntegration: .agy,
            agentName: ExternalAgent.agy.name,
            activity: thinking,
            now: afterHoldTime
        )
        #expect(agyAfterHold.message == nil)
        #expect(agyAfterHold.foregroundCommand == "swift build")

        // 没有钩子活动时仍以 herdr 文案兜底
        let noActivity = staleReportedNoTimestamp.resolving(
            hasPendingTasks: true,
            agentIntegration: .claudeCode,
            agentName: ExternalAgent.claudeCode.name,
            activity: nil,
            now: now
        )
        #expect(noActivity.message == "运行 rtk git status")

        // 阻塞等待确认与离线启动中保持最高优先级不变
        let blocked = BotRuntimeStatus(state: .blocked, blocked: BotBlockedPrompt(kind: .permission, message: "Allow?"))
        let resolvedBlocked = blocked.resolving(
            hasPendingTasks: true,
            agentIntegration: .claudeCode,
            agentName: ExternalAgent.claudeCode.name,
            activity: thinking,
            now: now
        )
        #expect(resolvedBlocked == blocked)

        let offline = BotRuntimeStatus.offline
        let resolvedOffline = offline.resolving(
            hasPendingTasks: true,
            agentIntegration: .codex,
            agentName: ExternalAgent.codex.name,
            activity: thinking,
            now: now
        )
        #expect(resolvedOffline.state == .working)
        #expect(resolvedOffline.message == L("启动 \(ExternalAgent.codex.name)", "Starting \(ExternalAgent.codex.name)"))
    }
}

/// 跨线程传递结果
private final class OutputBox: @unchecked Sendable {
    var value: String?
}
