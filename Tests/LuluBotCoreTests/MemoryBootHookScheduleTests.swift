import Foundation
import Testing
@testable import LuluBotCore

@Suite("会话开始的记忆召回")
struct MemoryBootHookScheduleTests {
    /// 用假的 ai-memory（固定输出一句记忆）跑召回脚本，返回脚本输出
    private func runScript(sessionKey: String) throws -> String {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lulubot-boot-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let memory = root.appendingPathComponent("ai-memory")
        try "#!/bin/sh\necho remembered\n".write(to: memory, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: memory.path)
        let db = root.appendingPathComponent("memory.db")
        try Data().write(to: db)
        let workspace = root.appendingPathComponent("ws", isDirectory: true)
        try MemoryBootHook.writeScript(
            namespace: "bot-x",
            memoryPath: memory.path,
            location: .init(database: db, home: root.appendingPathComponent("home", isDirectory: true)),
            workspace: workspace
        )
        let process = Process()
        process.executableURL = MemoryBootHook.scriptURL(workspace: workspace)
        process.environment = [Bot.sessionKeyEnvName: sessionKey]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        process.waitUntilExit()
        return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }

    @Test("主会话召回记忆，定时任务后台会话跳过")
    func skipsScheduleSession() throws {
        #expect(try runScript(sessionKey: "bot-x").contains("remembered"))
        #expect(try runScript(sessionKey: Bot.scheduleSessionName(base: "bot-x", scheduleId: "sched-poll-0001")).isEmpty)
    }
}
