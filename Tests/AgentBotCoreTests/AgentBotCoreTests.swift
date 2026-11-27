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
            agent: ExternalAgent(id: "plain", name: "Plain", command: ["true"], integration: .generic),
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
        env.screenshotOCRText = "OCR 文本"
        #expect(env.hasPayload)
        env.clearScreenshot()
        #expect(!env.hasPayload)
    }

    @Test("writeInboxBundle 正确落盘 context.json、ocr.txt、screenshot.png 与临时附件")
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
            screenshotOCRText: "识别出的屏幕文字",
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
        #expect(fm.fileExists(atPath: "\(task.inboxDirPath)/ocr.txt"))
        #expect(fm.fileExists(atPath: "\(task.inboxDirPath)/screenshot.png"))
        #expect(fm.fileExists(atPath: "\(task.inboxDirPath)/prompt.md"))
        #expect(fm.fileExists(atPath: "\(task.inboxDirPath)/attachments"))
        #expect(store.loadTasks().first?.id == task.id)
    }

    @Test("DeepSeekToolsClient 正确构造 multipart 请求体并解析 OCR 响应")
    func deepSeekOCRMultipartAndParsing() {
        let body = DeepSeekToolsClient.buildMultipartBody(
            boundary: "TEST-BOUNDARY",
            fileFieldName: "file",
            fileName: "sample.png",
            mimeType: "image/png",
            fileData: Data("PNGDATA".utf8),
            textFields: ["prompt": "extract markdown"]
        )
        let bodyText = String(data: body, encoding: .utf8) ?? ""
        #expect(bodyText.contains("name=\"prompt\""))
        #expect(bodyText.contains("extract markdown"))
        #expect(bodyText.contains("filename=\"sample.png\""))
        #expect(bodyText.contains("Content-Type: image/png"))

        let ocrJSON = Data(#"{"text":"识别文本"}"#.utf8)
        #expect(DeepSeekToolsClient.extractText(from: ocrJSON) == "识别文本")

        let ocrPagesJSON = Data(#"{"pages":[{"markdown":"第一页"},{"markdown":"第二页"}]}"#.utf8)
        #expect(DeepSeekToolsClient.extractText(from: ocrPagesJSON) == "第一页\n\n第二页")
    }

    @Test("EffectiveFeatures 门控与缺失权限汇总（含旧版 features.json 兼容解码）")
    func featureGatingAndLegacyDecoding() throws {
        let legacyJSON = Data(#"{"enableSelectionCapture":true,"enableScreenshot":false,"enableVoiceInput":true}"#.utf8)
        let decoded = try JSONDecoder().decode(FeatureSettings.self, from: legacyJSON)
        #expect(decoded.enableSelectionCapture == true)
        #expect(decoded.enableScreenshot == false)
        #expect(decoded.enableLocalVisionOCR == true)

        var settings = FeatureSettings()
        let missingAll = FeaturePrerequisites(
            hasDeepSeekAPIKey: false,
            hasAccessibilityPermission: false,
            hasScreenRecordingPermission: false
        )
        let gatedOff = EffectiveFeatures.evaluate(settings: settings, prerequisites: missingAll)
        #expect(!gatedOff.deepSeekOCR.isActive)
        #expect(!gatedOff.selectionCapture.isActive)
        #expect(!gatedOff.screenshot.isActive)
        #expect(gatedOff.localVisionOCR.isActive)
        #expect(gatedOff.missingPermissions == [.accessibility, .screenRecording])

        settings.enableScreenshot = false
        let partial = EffectiveFeatures.evaluate(settings: settings, prerequisites: missingAll)
        #expect(partial.missingPermissions == [.accessibility])

        let readyAll = FeaturePrerequisites(
            hasDeepSeekAPIKey: true,
            hasAccessibilityPermission: true,
            hasScreenRecordingPermission: true
        )
        let gatedReady = EffectiveFeatures.evaluate(settings: settings, prerequisites: readyAll)
        #expect(gatedReady.deepSeekOCR.isActive)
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
                hasDeepSeekAPIKey: false,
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
        #expect(catalog.count == 7)
        // 分组顺序：上下文 → 工具 → 技能 → Bot
        let order = catalog.map(\.category)
        #expect(order == [.context, .context, .context, .tool, .skill, .skill, .bot])
        #expect(catalog.last?.referenceName == "Writer")
        #expect(catalog.first { $0.contextAction == .regionScreenshot }?.isAvailable == false)
        #expect(catalog.first { $0.contextAction == .selection }?.isAvailable == true)
        #expect(MentionParser.filter(catalog, query: "rex").map(\.title) == ["rex"])
        #expect(MentionParser.filter(catalog, query: "剪贴").map(\.contextAction) == [.clipboard])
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
