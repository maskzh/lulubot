import Foundation
import Testing
@testable import BotDockCore

@Suite("BotDockCore 核心能力测试")
struct BotDockCoreTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("botdock-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("BotStore 初始化默认共享 MCP 与内置收件箱 Skill")
    func bootstrapCreatesDefaults() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = BotStore(rootURL: root)
        try store.bootstrap()

        let mcps = store.loadSharedMCPs()
        #expect(mcps.contains(where: { $0.name == BotStore.builtinMemoryMCPName }))

        let skills = store.listSharedSkills()
        #expect(skills.contains(BotStore.builtinInboxSkillName))
    }

    @Test("ContextSelection 按勾选项精确过滤系统上下文")
    func contextSelectionFiltersEnvelope() {
        let raw = ContextEnvelope(
            appName: "Safari",
            bundleIdentifier: "com.apple.Safari",
            windowTitle: "GitHub",
            selectedText: "herdr-core",
            browserURL: "https://github.com/herdrdev/herdr-core",
            selectedFilePaths: ["/tmp/a.txt"],
            axTreeMarkdown: "- [Window] GitHub",
            screenshotTempPath: "/tmp/shot.png"
        )
        let selection = ContextSelection(
            includeAppMetadata: true,
            includeSelectedText: true,
            includeBrowserURL: false,
            includeSelectedFiles: false,
            includeAXTree: false,
            includeScreenshot: true
        )
        let filtered = selection.filtered(raw)
        #expect(filtered.appName == "Safari")
        #expect(filtered.selectedText == "herdr-core")
        #expect(filtered.browserURL == nil)
        #expect(filtered.selectedFilePaths.isEmpty)
        #expect(filtered.axTreeMarkdown == nil)
        #expect(filtered.screenshotTempPath == "/tmp/shot.png")
    }

    @Test("writeInboxBundle 正确落盘 context.json、ax_tree.md、ocr.txt、screenshot.png 与临时附件")
    func inboxBundlePersistence() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = BotStore(rootURL: root)
        try store.bootstrap()

        let workspace = root.appendingPathComponent("bots/demo", isDirectory: true)
        let bot = Bot(name: "Demo", engine: .agy, workspacePath: workspace.path)

        let fakeShot = root.appendingPathComponent("temp-shot.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: fakeShot)

        let fakePasted = root.appendingPathComponent("pasted.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: fakePasted)

        let context = ContextEnvelope(
            appName: "Finder",
            selectedText: "测试选中",
            axTreeMarkdown: "- [Group] Content",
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

        let task = try store.writeInboxBundle(for: bot, prompt: "帮我总结", context: context)
        let fm = FileManager.default
        #expect(fm.fileExists(atPath: "\(task.inboxDirPath)/context.json"))
        #expect(fm.fileExists(atPath: "\(task.inboxDirPath)/ax_tree.md"))
        #expect(fm.fileExists(atPath: "\(task.inboxDirPath)/ocr.txt"))
        #expect(fm.fileExists(atPath: "\(task.inboxDirPath)/screenshot.png"))
        #expect(fm.fileExists(atPath: "\(task.inboxDirPath)/prompt.md"))
        #expect(fm.fileExists(atPath: "\(task.inboxDirPath)/attachments"))

        let loadedTasks = store.loadTasks()
        #expect(loadedTasks.first?.id == task.id)
    }

    @Test("DeepSeekToolsClient 正确构造 multipart 请求体并解析 OCR/ASR 响应")
    func deepSeekToolsMultipartAndParsing() {
        let body = DeepSeekToolsClient.buildMultipartBody(
            boundary: "TEST-BOUNDARY",
            fileFieldName: "file",
            fileName: "sample.wav",
            mimeType: "audio/wav",
            fileData: Data("WAVDATA".utf8),
            textFields: ["prompt": "extract markdown"]
        )
        let bodyText = String(data: body, encoding: .utf8) ?? ""
        #expect(bodyText.contains("name=\"prompt\""))
        #expect(bodyText.contains("extract markdown"))
        #expect(bodyText.contains("filename=\"sample.wav\""))
        #expect(bodyText.contains("Content-Type: audio/wav"))

        let asrJSON = Data(#"{"request_id":"req_1","text":"帮我总结这个页面","duration_ms":1200}"#.utf8)
        #expect(DeepSeekToolsClient.extractText(from: asrJSON) == "帮我总结这个页面")

        let ocrPagesJSON = Data(#"{"pages":[{"markdown":"第一页"},{"markdown":"第二页"}]}"#.utf8)
        #expect(DeepSeekToolsClient.extractText(from: ocrPagesJSON) == "第一页\n\n第二页")
    }

    @Test("EffectiveFeatures 在缺少前提（Key/权限）时自动强制关闭，补齐后按用户开关生效")
    func featureGatingEnforcesPrerequisites() {
        var settings = FeatureSettings()
        let missingAll = FeaturePrerequisites(
            hasDeepSeekAPIKey: false,
            hasAccessibilityPermission: false,
            hasScreenRecordingPermission: false
        )
        let gatedOff = EffectiveFeatures.evaluate(settings: settings, prerequisites: missingAll)
        #expect(!gatedOff.voiceInput.isActive)
        #expect(!gatedOff.deepSeekOCR.isActive)
        #expect(!gatedOff.axTree.isActive)
        #expect(!gatedOff.screenshot.isActive)
        #expect(gatedOff.voiceInput.unavailableReason != nil)
        #expect(gatedOff.localVisionOCR.isActive)

        let readyAll = FeaturePrerequisites(
            hasDeepSeekAPIKey: true,
            hasAccessibilityPermission: true,
            hasScreenRecordingPermission: true
        )
        settings.enableVoiceInput = false
        let gatedReady = EffectiveFeatures.evaluate(settings: settings, prerequisites: readyAll)
        #expect(gatedReady.deepSeekOCR.isActive)
        #expect(gatedReady.axTree.isActive)
        #expect(gatedReady.screenshot.isActive)
        #expect(gatedReady.voiceInput.isAvailable)
        #expect(!gatedReady.voiceInput.isActive)
    }

    @Test("ClaudeCodeAdapter 与 AgyAdapter 正确注入共享 MCP、Skill 软链与指令块")
    func adaptersPrepareWorkspace() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = BotStore(rootURL: root)
        try store.bootstrap()
        let mcps = store.loadSharedMCPs()
        let fm = FileManager.default

        // 验证 ClaudeCodeAdapter
        let claudeWS = root.appendingPathComponent("ws-claude", isDirectory: true)
        let claudeBot = Bot(name: "ClaudeBot", engine: .claudeCode, workspacePath: claudeWS.path)
        try ClaudeCodeAdapter().prepareWorkspace(
            for: claudeBot,
            sharedMCPs: mcps,
            sharedSkillsDir: store.sharedSkillsDirURL,
            fileManager: fm
        )
        #expect(fm.fileExists(atPath: claudeWS.appendingPathComponent(".mcp.json").path))
        #expect(fm.fileExists(atPath: claudeWS.appendingPathComponent(".claude/skills/botdock-inbox/SKILL.md").path))
        let claudeDoc = try String(contentsOf: claudeWS.appendingPathComponent("CLAUDE.md"), encoding: .utf8)
        #expect(claudeDoc.contains("bot-claudebot"))

        // 验证 AgyAdapter
        let agyWS = root.appendingPathComponent("ws-agy", isDirectory: true)
        let agyBot = Bot(name: "AgyBot", engine: .agy, workspacePath: agyWS.path)
        try AgyAdapter().prepareWorkspace(
            for: agyBot,
            sharedMCPs: mcps,
            sharedSkillsDir: store.sharedSkillsDirURL,
            fileManager: fm
        )
        // agy 不读取工作区级 MCP 配置，skills 走 .agents/skills
        #expect(!fm.fileExists(atPath: agyWS.appendingPathComponent(".botdock/mcp.json").path))
        #expect(fm.fileExists(atPath: agyWS.appendingPathComponent(".agents/skills/botdock-inbox/SKILL.md").path))
        let agyDoc = try String(contentsOf: agyWS.appendingPathComponent("AGENTS.md"), encoding: .utf8)
        #expect(agyDoc.contains("bot-agybot"))
    }

    @Test("JSONRPCRequest 编码符合 JSON-RPC 2.0 规范")
    func jsonRPCEncoding() throws {
        let req = JSONRPCRequest(id: 7, method: "terminal.list", params: ["scope": "all"])
        let data = try JSONEncoder().encode(req)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        #expect(json?["jsonrpc"] as? String == "2.0")
        #expect(json?["id"] as? Int == 7)
        #expect(json?["method"] as? String == "terminal.list")
    }

    @Test("仅存在 herdr.sock 而缺少 hc 可执行文件时，HerdrCoreRuntime 不应判定为可用")
    func herdrRuntimeRequiresHCBinary() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let sock = root.appendingPathComponent("herdr.sock")
        try Data().write(to: sock)

        let runtime = HerdrCoreRuntime(
            socketClient: HerdrSocketClient(socketPath: sock.path),
            hcCandidatePaths: [root.appendingPathComponent("missing-hc").path]
        )
        #expect(!runtime.isAvailable())
    }

    @Test("会话状态只取目标会话自身的状态，不受其他会话影响")
    func herdrSessionStateIsScopedPerSession() {
        let listing: [String: Any] = [
            "result": [
                ["name": "botdock-other", "state": "working"],
                ["name": "botdock-mine", "state": "idle"]
            ]
        ]
        #expect(HerdrCoreRuntime.parseSessionState(fromJSON: listing, sessionName: "botdock-mine") == .idle)
        #expect(HerdrCoreRuntime.parseSessionState(fromJSON: listing, sessionName: "botdock-other") == .working)
        #expect(HerdrCoreRuntime.parseSessionState(fromJSON: listing, sessionName: "botdock-absent") == nil)

        let lsOutput = """
        NAME            STATE
        botdock-other   working
        botdock-mine    blocked
        """
        #expect(HerdrCoreRuntime.parseSessionState(fromLsOutput: lsOutput, sessionName: "botdock-mine") == .blocked)
        #expect(HerdrCoreRuntime.parseSessionState(fromLsOutput: lsOutput, sessionName: "botdock-absent") == nil)
    }

    @Test("runProcess 在大输出下不死锁")
    func runProcessDrainsLargeOutput() throws {
        let output = try runProcess(
            executable: "/bin/sh",
            arguments: ["-c", "head -c 300000 /dev/zero | tr '\\0' 'a'"],
            cwd: nil,
            timeout: 10
        )
        #expect(output.count == 300_000)
    }

    @Test("runProcess 超时后终止子进程并抛出超时错误")
    func runProcessTimesOut() {
        let start = Date()
        #expect(throws: RuntimeExecutionError.self) {
            try runProcess(executable: "/bin/sleep", arguments: ["5"], cwd: nil, timeout: 0.5)
        }
        #expect(Date().timeIntervalSince(start) < 3)
    }
}
