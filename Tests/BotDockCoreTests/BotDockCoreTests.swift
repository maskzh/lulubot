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

    /// 生成记录调用参数的假 hc：run 后 get 返回 working 状态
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

    @Test("优先使用 App 内置的 hc，并以独立 HC_SESSION 隔离用户自己的 core")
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
        let attach = runtime.attachShellCommand(for: bot)
        #expect(attach == "HC_SESSION=\(HerdrCoreRuntime.coreSessionName) '\(bundled.path)' attach bot-x")
    }

    @Test("缺少 hc 时 HerdrCoreRuntime 不可用")
    func herdrRuntimeUnavailableWithoutHC() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = HerdrCoreRuntime(
            bundledHCPath: root.appendingPathComponent("missing").path,
            hcCandidatePaths: []
        )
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
        try await runtime.ensureSession(for: bot, launchCommand: ["agy"])
        #expect(await runtime.queryState(for: bot) == .working)
        // 会话已存在时不重复创建
        try await runtime.ensureSession(for: bot, launchCommand: ["agy"])

        let task = DispatchTask(botId: bot.id, botName: bot.name, prompt: "hi", inboxDirPath: root.path, resultFilePath: "\(root.path)/result.md")
        try await runtime.dispatch(task: task, to: bot, message: "[botdock-inbox] hello", oneShotCommand: nil)

        let lines = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
        let session = HerdrCoreRuntime.coreSessionName
        #expect(lines.allSatisfy { $0.hasPrefix("\(session)|") })
        #expect(lines.filter { $0.contains("|run ") }.count == 1)
        #expect(lines.contains("\(session)|run --bg --name bot-x --cwd \(root.path) --no-parent --label botdock=1 -- agy"))
        // hc send 自带回车，消息不应再额外追加换行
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
              echo '{"error":{"hint":"run hc server restart on this machine, then retry","kind":"unavailable","message":"no holder: holder build 1:2:3:4 is not current for core build 1:5:6:4"}}' >&2
              exit 5
            fi ;;
          get)
            echo 'no such terminal' >&2; exit 1 ;;
        esac
        """
        try script.write(to: hc, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hc.path)

        let runtime = HerdrCoreRuntime(bundledHCPath: hc.path, hcCandidatePaths: [])
        let bot = Bot(name: "X", engine: .agy, workspacePath: root.path, herdrSessionName: "bot-x")
        try await runtime.ensureSession(for: bot, launchCommand: ["agy"])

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
        Accessing workspace:
        /Users/test/.botdock/bots/assistant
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
        try await runtime.dispatch(task: task, to: bot, message: "hello", oneShotCommand: nil)

        let lines = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
        let session = HerdrCoreRuntime.coreSessionName
        #expect(lines.contains("\(session)|keys bot-x enter"))
        #expect(lines.filter { $0.hasPrefix("\(session)|send bot-x ") }.count == 2)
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

    @Test("旧版 bots.json（无 onboarding 字段）仍可解码")
    func botDecodesLegacyJSON() throws {
        let legacy = #"[{"id":"a1","name":"Assistant","engine":"agy","workspacePath":"/tmp/a","herdrSessionName":"bot-assistant","memoryNamespace":"bot-assistant","enabledMCPs":[],"enabledSkills":["botdock-inbox"],"createdAt":"2026-11-20T00:00:00Z"}]"#
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let bots = try decoder.decode([Bot].self, from: Data(legacy.utf8))
        #expect(bots.first?.isOnboarding == false)
        #expect(bots.first?.summary == nil)
    }

    @Test("对话式创建：只选引擎生成草稿 Bot，agent 写回 profile.json 后完成创建")
    func conversationalBotOnboarding() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BotStore(rootURL: root)
        try store.bootstrap()

        let draft = store.makeDraftBot(engine: .agy)
        #expect(draft.isOnboarding)
        #expect(draft.engine == .agy)
        #expect(draft.workspacePath.hasPrefix(store.botsDataDirURL.path))
        try store.upsertBot(draft)

        // 尚未写回 profile 时不变
        #expect(try store.applyOnboardingProfile(botId: draft.id) == nil)

        let task = try store.writeInboxBundle(for: draft, prompt: "引导创建", context: ContextEnvelope())
        let message = AgyAdapter().formatOnboardingMessage(for: task, bot: draft)
        #expect(message.hasPrefix("[botdock-onboarding]"))
        #expect(message.contains(task.resultFilePath))
        #expect(message.contains(BotStore.onboardingProfilePath(for: draft).path))

        let profileURL = BotStore.onboardingProfilePath(for: draft)
        try FileManager.default.createDirectory(at: profileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"name":"阅读助理","summary":"帮我读论文并做摘要"}"#.utf8).write(to: profileURL)

        let applied = try #require(try store.applyOnboardingProfile(botId: draft.id))
        #expect(applied.name == "阅读助理")
        #expect(applied.summary == "帮我读论文并做摘要")
        #expect(!applied.isOnboarding)
        // 会话名不变，避免与已启动的 herdr 终端失联
        #expect(applied.herdrSessionName == draft.herdrSessionName)
        #expect(store.loadBots().first(where: { $0.id == draft.id }) == applied)
    }

    @Test("汇总被系统权限挡住的已开启能力，按权限去重并保持固定顺序")
    func missingPermissionsForEnabledFeatures() {
        var settings = FeatureSettings()
        let prereq = FeaturePrerequisites(
            hasDeepSeekAPIKey: false,
            hasAccessibilityPermission: false,
            hasScreenRecordingPermission: false
        )
        let all = EffectiveFeatures.evaluate(settings: settings, prerequisites: prereq)
        // 缺 DeepSeek Key 不属于系统权限
        #expect(all.missingPermissions == [.accessibility, .screenRecording])
        #expect(all.axTree.blockingPermission == .accessibility)
        #expect(all.voiceInput.blockingPermission == nil)

        // 用户关掉的能力不算缺权限
        settings.enableScreenshot = false
        let partial = EffectiveFeatures.evaluate(settings: settings, prerequisites: prereq)
        #expect(partial.missingPermissions == [.accessibility])
    }
}
