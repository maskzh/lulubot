import Foundation
import Testing
@testable import AgentBotCore

@Suite("AgentBotCore 核心能力测试")
struct AgentBotCoreTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentbot-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("BotStore 初始化内置收件箱 Skill 并能发现技能")
    func bootstrapAndSkillDiscovery() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = BotStore(rootURL: root)
        try store.bootstrap()

        #expect(store.loadSharedMCPs().isEmpty)
        #expect(store.listSharedSkills().contains(BotStore.builtinInboxSkillName))

        let bot = Bot(name: "Demo", agentId: ExternalAgent.agy.id, workspacePath: root.appendingPathComponent("bots/demo").path)
        try WorkspaceProvisioner.prepareWorkspace(
            for: bot,
            agent: ExternalAgent(id: "plain", name: "Plain", command: ["true"], integration: .codex),
            helpers: AgentBotHelpers(mcpPath: "/x/agentbot-mcp", memoryPath: nil),
            sharedMCPs: store.loadSharedMCPs(),
            sharedSkillsDir: store.sharedSkillsDirURL
        )
        let discovered = store.discoverAvailableSkills(for: bot)
        #expect(discovered.contains(BotStore.builtinInboxSkillName))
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
        #expect(decoded.enableScreenshot == false)
        #expect(decoded.quickEntryHotKey == nil)

        var settings = FeatureSettings()
        let missingAll = FeaturePrerequisites(
            hasAccessibilityPermission: false,
            hasScreenRecordingPermission: false
        )
        let gatedOff = EffectiveFeatures.evaluate(settings: settings, prerequisites: missingAll)
        #expect(!gatedOff.selectionCapture.isActive)
        #expect(!gatedOff.screenshot.isActive)
        #expect(gatedOff.missingPermissions == [.accessibility, .screenRecording])

        settings.enableScreenshot = false
        let partial = EffectiveFeatures.evaluate(settings: settings, prerequisites: missingAll)
        #expect(partial.missingPermissions == [.accessibility])

        let readyAll = FeaturePrerequisites(
            hasAccessibilityPermission: true,
            hasScreenRecordingPermission: true
        )
        let gatedReady = EffectiveFeatures.evaluate(settings: settings, prerequisites: readyAll)
        #expect(gatedReady.selectionCapture.isActive)
        #expect(gatedReady.screenshot.isAvailable && !gatedReady.screenshot.isActive)
    }

    @Test("MentionParser 解析 @ 查询并按上下文、工具、技能、Bot 组织候选")
    func mentionParserAndCatalog() {
        #expect(MentionParser.activeQuery(in: "帮我总结 @截")?.query == "截")
        #expect(MentionParser.activeQuery(in: "email@example.com") == nil)
        #expect(MentionParser.activeQuery(in: "@框选截图 好了") == nil)
        #expect(MentionParser.activeQuery(in: "@")?.query == "")

        let features = EffectiveFeatures.evaluate(
            settings: FeatureSettings(),
            prerequisites: FeaturePrerequisites(
                    hasAccessibilityPermission: true,
                hasScreenRecordingPermission: false
            )
        )
        let catalog = MentionParser.buildCatalog(
            features: features,
            skills: ["agentbot-inbox", "rex"],
            tools: ["memory"],
            bots: [("Writer", "润色稿件")]
        )
        #expect(catalog.count == 9)
        // 分组顺序：上下文（5 项含待办提醒与近期日程）→ 工具 → 技能 → Bot
        let order = catalog.map(\.category)
        #expect(order == [.context, .context, .context, .context, .context, .tool, .skill, .skill, .bot])
        #expect(catalog.last?.referenceName == "Writer")
        #expect(catalog.first { $0.contextAction == .regionScreenshot }?.isAvailable == false)
        #expect(catalog.first { $0.contextAction == .selection }?.isAvailable == true)
        #expect(MentionParser.filter(catalog, query: "rex").map(\.title) == ["rex"])
        #expect(MentionParser.filter(catalog, query: "剪贴").map(\.contextAction) == [.clipboard])
        #expect(MentionParser.filter(catalog, query: "日程").map(\.contextAction) == [.calendarToday])
        #expect(MentionParser.filter(catalog, query: "提醒").map(\.contextAction) == [.remindersPending])

        // 内联 @ 引用解析（支持空格名称与去重，忽略邮箱）
        let extracted = MentionParser.extractMentions(
            in: "用 @memory 和 @Writer 查一下 test@example.com，再找 @Writer",
            catalog: catalog
        )
        #expect(extracted.map(\.referenceName) == ["memory", "Writer"])
    }

    @Test("SystemActionBridge 跨进程请求与响应闭环")
    func systemActionBridgeRoundTrip() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentbot-bridge-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let bridge = SystemActionBridge(bridgeDirURL: dir)
        let responder = Task {
            for _ in 0..<40 {
                let pending = bridge.consumePendingRequests()
                if let req = pending.first {
                    #expect(req.action == "reminders_list")
                    #expect(req.arguments["query"] == "买菜")
                    bridge.writeResponse(SystemActionResponse(id: req.id, ok: true, output: "- [ ] 买菜"))
                    return
                }
                try? await Task.sleep(for: .milliseconds(25))
            }
        }

        let output = try await bridge.invoke(
            action: "reminders_list",
            arguments: ["query": "买菜"],
            timeout: .seconds(3)
        )
        await responder.value
        #expect(output == "- [ ] 买菜")
    }

    @Test("MessageSegment 与 InlineToken 持久化并自动重映射临时附件路径")
    func inlineTokenPersistenceAndPathRemapping() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentbot-segments-test-\(UUID().uuidString)", isDirectory: true)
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
}
