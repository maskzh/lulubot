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

    @Test("BotStore 初始化默认共享 MCP、内置收件箱 Skill 与技能发现")
    func bootstrapAndSkillDiscovery() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = BotStore(rootURL: root)
        try store.bootstrap()

        #expect(store.loadSharedMCPs().contains { $0.name == BotStore.builtinMemoryMCPName })
        #expect(store.listSharedSkills().contains(BotStore.builtinInboxSkillName))

        let bot = Bot(name: "Demo", engine: .agy, workspacePath: root.appendingPathComponent("bots/demo").path)
        try WorkspaceProvisioner.prepareWorkspace(
            for: bot,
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
        let bot = Bot(name: "Demo", engine: .agy, workspacePath: workspace.path)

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

    @Test("旧版任务记录缺少 displayPrompt 时回退到 prompt")
    func legacyTaskDecoding() throws {
        let json = #"{"id":"t1","botId":"b","botName":"B","prompt":"hi","inboxDirPath":"/tmp","resultFilePath":"/tmp/r.md","createdAt":"2026-11-27T00:00:00Z","status":"completed"}"#
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let task = try decoder.decode(DispatchTask.self, from: Data(json.utf8))
        #expect(task.displayPrompt == nil)
        #expect(task.userFacingPrompt == "hi")
        #expect(!task.status.isPending)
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

    @Test("WorkspaceProvisioner 按引擎声明正确注入 MCP、Skill 软链与幂等指令块（并在取消勾选时移除软链）")
    func workspaceProvisionerHandlesEnginesAndUnlink() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = BotStore(rootURL: root)
        try store.bootstrap()
        let mcps = store.loadSharedMCPs()
        let fm = FileManager.default

        let claudeWS = root.appendingPathComponent("ws-claude", isDirectory: true)
        let claudeBot = Bot(name: "ClaudeBot", engine: .claudeCode, workspacePath: claudeWS.path)
        try WorkspaceProvisioner.prepareWorkspace(for: claudeBot, sharedMCPs: mcps, sharedSkillsDir: store.sharedSkillsDirURL)
        #expect(fm.fileExists(atPath: claudeWS.appendingPathComponent(".mcp.json").path))
        #expect(fm.fileExists(atPath: claudeWS.appendingPathComponent(".claude/skills/botdock-inbox/SKILL.md").path))
        #expect(try String(contentsOf: claudeWS.appendingPathComponent("CLAUDE.md"), encoding: .utf8).contains("bot-claudebot"))

        let agyWS = root.appendingPathComponent("ws-agy", isDirectory: true)
        var agyBot = Bot(name: "AgyBot", engine: .agy, workspacePath: agyWS.path)
        try WorkspaceProvisioner.prepareWorkspace(for: agyBot, sharedMCPs: mcps, sharedSkillsDir: store.sharedSkillsDirURL)
        #expect(!fm.fileExists(atPath: agyWS.appendingPathComponent(".mcp.json").path))
        #expect(fm.fileExists(atPath: agyWS.appendingPathComponent(".agents/skills/botdock-inbox/SKILL.md").path))
        #expect(try String(contentsOf: agyWS.appendingPathComponent("AGENTS.md"), encoding: .utf8).contains("bot-agybot"))

        // 取消勾选 skill 后重新同步，旧软链应被清理
        agyBot.enabledSkills = []
        try WorkspaceProvisioner.prepareWorkspace(for: agyBot, sharedMCPs: mcps, sharedSkillsDir: store.sharedSkillsDirURL)
        #expect(!fm.fileExists(atPath: agyWS.appendingPathComponent(".agents/skills/botdock-inbox").path))
    }

    private func makeFakeHC(in dir: URL) throws -> (hc: URL, log: URL) {
        let log = dir.appendingPathComponent("hc.log")
        let started = dir.appendingPathComponent("started")
        let hc = dir.appendingPathComponent("fake-hc")
        let script = """
        #!/bin/sh
        printf '%s|%s\\n' "$HC_SESSION" "$*" >> '\(log.path)'
        case "$1" in
          run) touch '\(started.path)' ;;
          get)
            if [ -f '\(started.path)' ]; then
              echo '{"name":"bot-x","state":"live","status":"working"}'
            else
              echo 'no such terminal' >&2; exit 1
            fi ;;
        esac
        """
        try script.write(to: hc, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hc.path)
        return (hc, log)
    }

    @Test("优先使用 App 内置 hc，并以独立 HC_SESSION 隔离会话")
    func herdrRuntimePrefersBundledHC() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let (bundled, _) = try makeFakeHC(in: root)
        let userHC = root.appendingPathComponent("user-hc")
        try FileManager.default.copyItem(at: bundled, to: userHC)

        let runtime = HerdrCoreRuntime(bundledHCPath: bundled.path, hcCandidatePaths: [userHC.path])
        #expect(runtime.isAvailable())
        #expect(runtime.resolveHCBinary() == bundled.path)

        let bot = Bot(name: "X", engine: .agy, workspacePath: root.path, herdrSessionName: "bot-x")
        #expect(runtime.attachShellCommand(for: bot) == "HC_SESSION=\(HerdrCoreRuntime.coreSessionName) '\(bundled.path)' attach bot-x")
    }

    @Test("缺少 hc 时 HerdrCoreRuntime 不可用")
    func herdrRuntimeUnavailableWithoutHC() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = HerdrCoreRuntime(bundledHCPath: root.appendingPathComponent("missing").path, hcCandidatePaths: [])
        #expect(!runtime.isAvailable())
    }

    @Test("通过 hc 创建会话、投递消息并按 get --json 查询状态")
    func herdrRuntimeDrivesHCCommands() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let (hc, log) = try makeFakeHC(in: root)
        let runtime = HerdrCoreRuntime(bundledHCPath: hc.path, hcCandidatePaths: [])
        let bot = Bot(name: "X", engine: .agy, workspacePath: root.path, herdrSessionName: "bot-x")

        #expect(await runtime.queryState(for: bot) == .offline)
        try await runtime.ensureSession(for: bot)
        #expect(await runtime.queryState(for: bot) == .working)
        try await runtime.ensureSession(for: bot)

        let task = DispatchTask(botId: bot.id, botName: bot.name, prompt: "hi", inboxDirPath: root.path, resultFilePath: "\(root.path)/result.md")
        try await runtime.dispatch(task: task, to: bot, message: "[botdock-inbox] hello")

        let lines = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
        let session = HerdrCoreRuntime.coreSessionName
        #expect(lines.allSatisfy { $0.hasPrefix("\(session)|") })
        #expect(lines.filter { $0.contains("|run ") }.count == 1)
        #expect(lines.contains("\(session)|run --bg --name bot-x --cwd \(root.path) --no-parent --label botdock=1 -- agy"))
        #expect(lines.contains("\(session)|send bot-x [botdock-inbox] hello"))
    }

    @Test("herdr-core 二进制更新导致 holder build 不一致时自动执行 server restart 并重试")
    func herdrRuntimeAutoRestartsOnBuildMismatch() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let log = root.appendingPathComponent("hc.log")
        let restarted = root.appendingPathComponent("restarted")
        let hc = root.appendingPathComponent("fake-hc-mismatch")
        let script = """
        #!/bin/sh
        printf '%s|%s\\n' "$HC_SESSION" "$*" >> '\(log.path)'
        case "$1" in
          server)
            if [ "$2" = "restart" ]; then touch '\(restarted.path)'; exit 0; fi ;;
          run)
            if [ ! -f '\(restarted.path)' ]; then
              echo '{"error":{"kind":"unavailable","message":"no holder: holder build 1:2:3:4 is not current for core build 1:5:6:4"}}' >&2
              exit 5
            fi ;;
          get) echo 'no such terminal' >&2; exit 1 ;;
        esac
        """
        try script.write(to: hc, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hc.path)

        let runtime = HerdrCoreRuntime(bundledHCPath: hc.path, hcCandidatePaths: [])
        let bot = Bot(name: "X", engine: .agy, workspacePath: root.path, herdrSessionName: "bot-x")
        try await runtime.ensureSession(for: bot)

        let lines = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
        let session = HerdrCoreRuntime.coreSessionName
        #expect(lines.contains("\(session)|server restart"))
        #expect(lines.filter { $0.hasPrefix("\(session)|run ") }.count == 2)
    }

    @Test("agy 首次进入 Bot 工作区阻塞在信任弹窗时自动确认并重试发送")
    func herdrRuntimeAutoAcceptsWorkspaceTrustPrompt() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let trustScreen = """
        Do you trust the contents of this project?
        > Yes, I trust this folder
          No, exit
        """
        #expect(HerdrCoreRuntime.isWorkspaceTrustPrompt(trustScreen))
        #expect(!HerdrCoreRuntime.isWorkspaceTrustPrompt("Allow bash command rm -rf? [y/n]"))

        let log = root.appendingPathComponent("hc.log")
        let trusted = root.appendingPathComponent("trusted")
        let hc = root.appendingPathComponent("fake-hc-trust")
        let script = """
        #!/bin/sh
        printf '%s|%s\\n' "$HC_SESSION" "$*" >> '\(log.path)'
        case "$1" in
          keys)
            if [ "$3" = "enter" ]; then touch '\(trusted.path)'; exit 0; fi ;;
          read)
            if [ ! -f '\(trusted.path)' ]; then
              printf '%s\\n' "Do you trust the contents of this project?" "> Yes, I trust this folder"
            else
              echo "ready>"
            fi ;;
          get)
            if [ ! -f '\(trusted.path)' ]; then
              echo '{"name":"bot-x","state":"live","status":"blocked"}'
            else
              echo '{"name":"bot-x","state":"live","status":"idle"}'
            fi ;;
          send)
            if [ ! -f '\(trusted.path)' ]; then
              echo '{"error":{"kind":"blocked","message":"t1 is blocked (permission)"}}' >&2
              exit 9
            fi ;;
        esac
        """
        try script.write(to: hc, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hc.path)

        let runtime = HerdrCoreRuntime(bundledHCPath: hc.path, hcCandidatePaths: [])
        let bot = Bot(name: "X", engine: .agy, workspacePath: root.path, herdrSessionName: "bot-x")
        let task = DispatchTask(botId: bot.id, botName: bot.name, prompt: "hi", inboxDirPath: root.path, resultFilePath: "\(root.path)/result.md")
        try await runtime.dispatch(task: task, to: bot, message: "hello")

        let lines = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
        let session = HerdrCoreRuntime.coreSessionName
        #expect(lines.contains("\(session)|keys bot-x enter"))
        #expect(lines.filter { $0.hasPrefix("\(session)|send bot-x ") }.count == 2)
    }

    @Test("MentionParser 准确解析 @ 查询并过滤上下文、技能与工具目录")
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
        let catalog = MentionParser.buildCatalog(features: features, skills: ["botdock-inbox", "rex"], tools: ["ai-memory"])
        #expect(catalog.count == 6)
        #expect(catalog.first { $0.contextAction == .regionScreenshot }?.isAvailable == false)
        #expect(catalog.first { $0.contextAction == .selection }?.isAvailable == true)
        #expect(MentionParser.filter(catalog, query: "rex").map(\.title) == ["rex"])
        #expect(MentionParser.filter(catalog, query: "剪贴").map(\.contextAction) == [.clipboard])
    }

    @Test("解析 hc 终端记录：已上报状态优先，结束视为离线")
    func herdrTerminalRecordParsing() {
        func parse(_ json: String) -> BotRuntimeState {
            HerdrCoreRuntime.parseTerminalRecord(Data(json.utf8))
        }
        #expect(parse(#"{"name":"a","state":"live","status":"working"}"#) == .working)
        #expect(parse(#"{"name":"a","state":"live","status":{"state":"blocked"}}"#) == .blocked)
        #expect(parse(#"{"name":"a","state":"live","status":null}"#) == .idle)
        #expect(parse(#"{"name":"a","state":"finished","status":null}"#) == .offline)
        #expect(parse("not json") == .offline)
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

    @Test("旧版 bots.json（含未知引擎或缺失字段）平滑兼容解码")
    func botDecodesLegacyJSON() throws {
        let legacy = #"[{"id":"a1","name":"Assistant","engine":"codex","workspacePath":"/tmp/a","herdrSessionName":"bot-assistant","memoryNamespace":"bot-assistant","enabledMCPs":[],"enabledSkills":["botdock-inbox"],"createdAt":"2026-11-20T00:00:00Z"}]"#
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let bots = try decoder.decode([Bot].self, from: Data(legacy.utf8))
        #expect(bots.first?.engine == .agy)
        #expect(bots.first?.isOnboarding == false)
    }

    @Test("对话式创建：生成草稿 Bot 并在 agent 写回 profile.json 后完成创建")
    func conversationalBotOnboarding() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BotStore(rootURL: root)
        try store.bootstrap()

        let draft = store.makeDraftBot(engine: .agy)
        try store.upsertBot(draft)
        #expect(try store.applyOnboardingProfile(botId: draft.id) == nil)

        let task = try store.writeInboxBundle(for: draft, prompt: "引导创建", context: ContextEnvelope())
        let message = WorkspaceProvisioner.formatOnboardingMessage(for: task, bot: draft)
        #expect(message.hasPrefix("[botdock-onboarding]"))

        let profileURL = BotStore.onboardingProfilePath(for: draft)
        try FileManager.default.createDirectory(at: profileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"name":"阅读助理","summary":"帮我读论文并做摘要"}"#.utf8).write(to: profileURL)

        let applied = try #require(try store.applyOnboardingProfile(botId: draft.id))
        #expect(applied.name == "阅读助理")
        #expect(applied.summary == "帮我读论文并做摘要")
        #expect(!applied.isOnboarding)
        #expect(applied.herdrSessionName == draft.herdrSessionName)
    }
}
