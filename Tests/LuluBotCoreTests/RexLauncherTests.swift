import Foundation
import Testing
@testable import LuluBotCore

@Suite("在 Rex 中打开")
struct RexLauncherTests {
    /// 记录调用参数并按顺序返回预设结果的假 Rex CLI
    private final class FakeRex: @unchecked Sendable {
        private let lock = NSLock()
        private var results: [Result<String, Error>]
        private(set) var calls: [[String]] = []

        init(_ results: [Result<String, Error>]) {
            self.results = results
        }

        func run(_ arguments: [String]) throws -> String {
            lock.lock()
            defer { lock.unlock() }
            calls.append(arguments)
            // 预设结果用尽后按失败处理，便于断言调用序列
            guard !results.isEmpty else { throw FakeError() }
            return try results.removeFirst().get()
        }
    }

    private struct FakeError: Error {}

    private static let newSessionJSON = """
    {"session_id": "session:new-1", "initial_windows": [{"window_id": "window:w-1", "block_ids": ["block:b-1"], "revision": 1}]}
    """

    @Test("CLI 在 Rex.app 包内，不可执行或未安装时返回 nil")
    func locatesCLI() throws {
        let app = FileManager.default.temporaryDirectory
            .appendingPathComponent("lulubot-rex-\(UUID().uuidString)/Rex.app", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: app.deletingLastPathComponent()) }
        #expect(RexLauncher.cliPath(appURL: nil) == nil)
        #expect(RexLauncher.cliPath(appURL: app) == nil)

        let cli = app.appendingPathComponent("Contents/Helpers/Rex Server.rex/Contents/MacOS/rex")
        try FileManager.default.createDirectory(at: cli.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: cli.path, contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755])
        #expect(RexLauncher.cliPath(appURL: app) == cli.path)
    }

    @Test("session 名带 LuluBot 前缀，命令参数直接运行 attach（不经 shell）")
    func buildsArguments() {
        #expect(RexLauncher.sessionLabel(botName: "鹿鹿") == "LuluBot · 鹿鹿")
        let command = ["/usr/bin/env", "HC_SESSION=lulubot", "/x/hc", "attach", "bot-lulu"]
        #expect(RexLauncher.newSessionArguments(label: "LuluBot · 鹿鹿", tabName: "bot-lulu", command: command) == [
            "new", "LuluBot · 鹿鹿", "--window", "bot-lulu", "--shell=none", "--json", "--",
            "/usr/bin/env", "HC_SESSION=lulubot", "/x/hc", "attach", "bot-lulu"
        ])
        #expect(RexLauncher.selectArguments(clientId: "client:c", tab: RexTab(sessionId: "session:s", windowId: "window:w")) == [
            "-C", "client:c", "do", "session.select", "session_id=session:s", "window_id=window:w"
        ])
    }

    @Test("herdr attach 参数：显式带 HC_SESSION，tab 关闭即结束 attach")
    func attachArguments() {
        let runtime = HerdrCoreRuntime(bundledHCPath: "/usr/local/bin/herdr-core", hcCandidatePaths: [])
        let args = runtime.attachArguments(forTerminal: "bot-demo")
        #expect(args.first == "/usr/bin/env")
        #expect(args[1] == "HC_SESSION=lulubot")
        #expect(Array(args.suffix(2)) == ["attach", "bot-demo"])
    }

    @Test("直接按固定格式新建 session，解析出 session / window id，不做任何查找")
    func createsSessionAndParsesOutput() async throws {
        let command = ["/usr/bin/env", "HC_SESSION=lulubot", "/x/hc", "attach", "bot-a"]
        let rex = FakeRex([.success(Self.newSessionJSON)])
        let tab = try await RexLauncher.openTab(
            sessionLabel: "LuluBot · A", tabName: "bot-a", command: command, run: rex.run
        )
        #expect(tab == RexTab(sessionId: "session:new-1", windowId: "window:w-1"))
        #expect(rex.calls == [[
            "new", "LuluBot · A", "--window", "bot-a", "--shell=none", "--json", "--",
            "/usr/bin/env", "HC_SESSION=lulubot", "/x/hc", "attach", "bot-a"
        ]])
    }

    @Test("新建失败、输出无法解析或缺少 window 时抛错（由调用方回退到终端）")
    func throwsOnFailure() async {
        await #expect(throws: (any Error).self) {
            try await RexLauncher.openTab(
                sessionLabel: "L", tabName: "t", command: ["x"], run: FakeRex([.failure(FakeError())]).run
            )
        }
        await #expect(throws: (any Error).self) {
            try await RexLauncher.openTab(
                sessionLabel: "L", tabName: "t", command: ["x"],
                run: FakeRex([.success("unknown command \"new\"")]).run
            )
        }
        await #expect(throws: (any Error).self) {
            try await RexLauncher.openTab(
                sessionLabel: "L", tabName: "t", command: ["x"],
                run: FakeRex([.success(#"{"session_id": "session:s", "initial_windows": []}"#)]).run
            )
        }
    }

    @Test("切到 tab：找到 Rex App 客户端后 session.select，失败返回 false")
    func selectsTab() async {
        let clients = """
        {"clients": [
          {"client_id": "client:cli", "principal": {"kind": "peer"}},
          {"client_id": "client:app", "info": {"kind": "app", "name": "Rex"}}
        ]}
        """
        let tab = RexTab(sessionId: "session:s", windowId: "window:w")
        let ok = FakeRex([.success(clients), .success("")])
        #expect(await RexLauncher.select(tab, run: ok.run))
        #expect(ok.calls == [
            ["client", "ls", "--json"],
            ["-C", "client:app", "do", "session.select", "session_id=session:s", "window_id=window:w"]
        ])
        // Remote Control 关闭：select 失败
        #expect(await RexLauncher.select(tab, run: FakeRex([.success(clients), .failure(FakeError())]).run) == false)
        // 没有 App 客户端
        #expect(await RexLauncher.select(tab, run: FakeRex([.success(#"{"clients": []}"#)]).run) == false)
    }
}
