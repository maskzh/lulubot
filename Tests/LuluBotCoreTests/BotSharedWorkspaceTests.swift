import Foundation
import Testing
@testable import LuluBotCore

@Suite("Bot 共享协作目录与指针传递")
struct BotSharedWorkspaceTests {
    private let helpers = LuluBotHelpers(mcpPath: "/usr/local/bin/lulubot-mcp", memoryPath: nil)

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lulubot-shared-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("BotStore.bootstrap 自动创建 bots/shared，pruneOrphanedState 不删除其中文件")
    func bootstrapAndPruneProtection() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BotStore(rootURL: root)
        try store.bootstrap()

        var isDir: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: store.botsSharedDirURL.path, isDirectory: &isDir))
        #expect(isDir.boolValue)
        #expect(store.botsSharedDirURL.lastPathComponent == BotStore.botsSharedDirName)

        let sharedHistory = store.botsSharedDirURL.appendingPathComponent("history.jsonl")
        try Data("{\"keep\":true}\n".utf8).write(to: sharedHistory)

        try store.pruneOrphanedState()

        #expect(FileManager.default.fileExists(atPath: sharedHistory.path))
    }

    @Test("BotInstructions.render 仅在开启 collaboration 工具组时包含共享目录路径")
    func instructionsRenderRespectsCollaborationFlag() throws {
        let sharedPath = "/tmp/custom-home/bots/shared"
        let baseBot = Bot(name: "Lulu", agentId: "claude-code", workspacePath: "/tmp/custom-home/bots/lulu")
        let enabledBot = baseBot.togglingToolGroup(.collaboration, enabled: true)
        let enabledRendered = BotInstructions.render(
            BotInstructions.defaultTemplate,
            for: enabledBot,
            sharedWorkspacePath: sharedPath
        )
        #expect(enabledRendered.contains(sharedPath))
        #expect(enabledRendered.contains("\(sharedPath)/<task_id>/"))
        #expect(enabledRendered.contains("禁止根目录散放"))
        #expect(enabledRendered.contains("共享目录"))

        let disabledBot = baseBot.togglingToolGroup(.collaboration, enabled: false)
        let disabledRendered = BotInstructions.render(
            BotInstructions.defaultTemplate,
            for: disabledBot,
            sharedWorkspacePath: sharedPath
        )
        #expect(!disabledRendered.contains(sharedPath))
        #expect(!disabledRendered.contains("共享目录"))
    }

    @Test("ExternalAgent.launchCommand 传入 sharedWorkspacePath 时正确放行 Claude Code / Codex / agy（含 symlink 与转义）")
    func launchCommandAllowsSharedWorkspace() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let ws = root.appendingPathComponent("bot-a", isDirectory: true)
        let shared = root.appendingPathComponent("shared", isDirectory: true)
        try FileManager.default.createDirectory(at: ws, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        let bot = Bot(name: "A", agentId: "claude-code", workspacePath: ws.path)
        let expectedSharedPaths = ExternalAgent.trustPaths(for: shared.path)

        // Claude Code：通过 --settings 注入共享目录权限，不再使用会触发启动确认弹窗的 --add-dir
        let claudeArgs = ExternalAgent.claudeCode.launchCommand(for: bot, helpers: helpers, sharedWorkspacePath: shared.path)
        #expect(!claudeArgs.contains("--add-dir"))
        let claudeSettingsIdx = try #require(claudeArgs.firstIndex(of: "--settings"))
        let claudeSettingsJSON = claudeArgs[claudeSettingsIdx + 1]
        let claudeParsed = try JSONSerialization.jsonObject(with: Data(claudeSettingsJSON.utf8)) as? [String: Any]
        let claudePermissions = try #require(claudeParsed?["permissions"] as? [String: Any])
        let additionalDirs = claudePermissions["additionalDirectories"] as? [String] ?? []
        let allowRules = claudePermissions["allow"] as? [String] ?? []
        #expect(additionalDirs == expectedSharedPaths)
        for path in expectedSharedPaths {
            #expect(path.hasPrefix("/"))
            let doubleSlashPattern = "/\(path)/**"
            #expect(doubleSlashPattern.hasPrefix("//"))
            #expect(allowRules.contains("Read(\(doubleSlashPattern))"))
            #expect(allowRules.contains("Edit(\(doubleSlashPattern))"))
            #expect(allowRules.contains("Write(\(doubleSlashPattern))"))
        }
        // 未传时不加 --add-dir 也不加 --settings
        let claudeDefault = ExternalAgent.claudeCode.launchCommand(for: bot, helpers: helpers)
        #expect(!claudeDefault.contains("--add-dir"))
        #expect(!claudeDefault.contains("--settings"))

        // Codex：追加 -c sandbox_workspace_write.writable_roots=[...]，并正确转义引号与反斜杠
        let codexArgs = ExternalAgent.codex.launchCommand(for: bot, helpers: helpers, sharedWorkspacePath: shared.path)
        let expectedRoots = expectedSharedPaths.map { "\"\($0)\"" }.joined(separator: ",")
        let expectedConfig = "sandbox_workspace_write.writable_roots=[\(expectedRoots)]"
        let configIdx = codexArgs.firstIndex(of: expectedConfig)
        #expect(configIdx != nil && configIdx! > 0 && codexArgs[configIdx! - 1] == "-c")

        let trickyPath = #"/tmp/dir with "quote" and \slash"#
        let codexTricky = ExternalAgent.codex.launchCommand(for: bot, helpers: helpers, sharedWorkspacePath: trickyPath)
        #expect(codexTricky.contains(#"sandbox_workspace_write.writable_roots=["/tmp/dir with \"quote\" and \\slash"]"#))
        // LoginShell 包装后参数仍被安全单引号包裹
        let wrapped = LoginShell.wrap(codexTricky)
        #expect(wrapped.last?.contains("sandbox_workspace_write.writable_roots=") == true)

        // agy：--settings JSON 的 trustedWorkspaces 包含共享目录与 realpath（去重）
        let agyArgs = ExternalAgent.agy.launchCommand(for: bot, helpers: helpers, sharedWorkspacePath: shared.path)
        let settingsIdx = try #require(agyArgs.firstIndex(of: "--settings"))
        let settingsJSON = agyArgs[settingsIdx + 1]
        let parsed = try JSONSerialization.jsonObject(with: Data(settingsJSON.utf8)) as? [String: Any]
        let trusted = parsed?["trustedWorkspaces"] as? [String] ?? []
        for path in expectedSharedPaths {
            #expect(trusted.contains(path))
        }
        #expect(trusted.count == Set(trusted).count)

        // Pi：无额外目录白名单参数
        let piDefault = ExternalAgent.pi.launchCommand(for: bot, helpers: helpers)
        let piWithShared = ExternalAgent.pi.launchCommand(for: bot, helpers: helpers, sharedWorkspacePath: shared.path)
        #expect(piDefault == piWithShared)
    }
}
