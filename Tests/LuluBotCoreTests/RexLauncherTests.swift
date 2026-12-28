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

        let appsDir = app.deletingLastPathComponent()
        let emptyDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lulubot-rex-empty-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: emptyDir) }
        #expect(RexLauncher.detectInstalledAppURL(searchDirectories: [emptyDir]) == nil)
        #expect(RexLauncher.detectInstalledAppURL(searchDirectories: [emptyDir, appsDir]) == app)
        // 标准目录未安装时，经由兜底路径（如非标准目录 NSWorkspace 定位）且含可执行 CLI 应命中；无 CLI 的路径被拒绝
        let missingCLIApp = emptyDir.appendingPathComponent("BrokenRex.app", isDirectory: true)
        #expect(RexLauncher.detectInstalledAppURL(searchDirectories: [emptyDir], fallbackAppURL: missingCLIApp) == nil)
        #expect(RexLauncher.detectInstalledAppURL(searchDirectories: [emptyDir], fallbackAppURL: app) == app)
    }

    @Test("双端入口决策与统一图标常量：有 Rex 仅显示 Rex，无 Rex 时 Mac 显示终端、iOS 隐藏")
    func resolvesSessionTerminalEntryAndSharedIcon() {
        #expect(SessionTerminalEntry.symbolName == "terminal")
        #expect(SessionTerminalEntry.resolve(isRexInstalled: true, platform: .macOS) == .rex)
        #expect(SessionTerminalEntry.resolve(isRexInstalled: true, platform: .iOS) == .rex)
        #expect(SessionTerminalEntry.resolve(isRexInstalled: false, platform: .macOS) == .terminal)
        #expect(SessionTerminalEntry.resolve(isRexInstalled: false, platform: .iOS) == nil)
    }

    @Test("终端入口文案唯一数据源：Rex 与终端各自的界面标题")
    func entryOpenTitles() {
        #expect(SessionTerminalEntry.rex.openTitle == L("在 Rex 中打开", "Open in Rex"))
        #expect(SessionTerminalEntry.terminal.openTitle == L("在终端中打开", "Open in Terminal"))
    }

    @Test("session 名带 Lulu Bot 前缀，命令参数直接运行 attach（不经 shell）")
    func buildsArguments() {
        #expect(RexLauncher.sessionLabel(botName: "Lulu") == "Lulu Bot · Lulu")
        let command = ["/usr/bin/env", "HC_SESSION=lulubot", "/x/hc", "attach", "bot-lulu"]
        #expect(RexLauncher.newSessionArguments(label: "Lulu Bot · Lulu", tabName: "bot-lulu", command: command) == [
            "new", "Lulu Bot · Lulu", "--window", "bot-lulu", "--shell=none", "--json", "--",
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

    /// 有状态的假 Rex CLI：模拟 session / window 的增删查，用于去重与并发场景
    private final class StatefulRex: @unchecked Sendable {
        struct Session {
            let id: String
            let label: String
            var windows: [(id: String, label: String)]
        }

        private let lock = NSLock()
        private var sessions: [Session]
        private var nextId = 0
        private var _calls: [[String]] = []
        var calls: [[String]] { lock.withLock { _calls } }
        var sessionLabels: [String] { lock.withLock { sessions.map(\.label) } }

        init(_ sessions: [Session] = []) {
            self.sessions = sessions
        }

        func run(_ arguments: [String]) async throws -> String {
            // 模拟 CLI 耗时，放大并发请求的交错
            try await Task.sleep(nanoseconds: 5_000_000)
            return try lock.withLock { try handle(arguments) }
        }

        private func makeId(_ kind: String) -> String {
            nextId += 1
            return "\(kind):\(nextId)"
        }

        private func json(_ object: Any) throws -> String {
            String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        }

        private func handle(_ args: [String]) throws -> String {
            _calls.append(args)
            switch (args[0], args.count > 1 ? args[1] : "") {
            case ("ls", _):
                return try json(["sessions": sessions.map { ["session_id": $0.id, "label": $0.label] }])
            case ("new", _):
                let session = Session(id: makeId("session"), label: args[1], windows: [(makeId("window"), args[3])])
                sessions.append(session)
                return try json(["session_id": session.id, "initial_windows": [["window_id": session.windows[0].id]]])
            case ("window", "ls"):
                guard let session = sessions.first(where: { $0.id == args[3] }) else { throw FakeError() }
                return try json(["session_id": session.id, "windows": session.windows.map { ["window_id": $0.id, "label": $0.label] }])
            case ("window", "new"):
                guard let index = sessions.firstIndex(where: { $0.id == args[3] }) else { throw FakeError() }
                let window = (id: makeId("window"), label: args[4])
                sessions[index].windows.append(window)
                return try json(["window_id": window.id])
            case ("focus", _):
                return ""
            default:
                throw FakeError()
            }
        }
    }

    private static let command = ["/usr/bin/env", "HC_SESSION=lulubot", "/x/hc", "attach", "bot-a"]

    @Test("都不存在时才新建 session，并带上首个 tab")
    func createsSessionWhenMissing() async throws {
        let rex = StatefulRex([.init(id: "session:other", label: "别人的", windows: [])])
        let tab = try await RexLauncher.openTab(
            sessionLabel: "LuluBot · A", tabName: "bot-a", command: Self.command, recordedSessionId: nil, run: rex.run
        )
        #expect(tab == RexTab(sessionId: "session:1", windowId: "window:2"))
        #expect(rex.calls == [
            ["ls", "--json"],
            ["new", "LuluBot · A", "--window", "bot-a", "--shell=none", "--json", "--"] + Self.command
        ])
    }

    @Test("优先复用记录的 session_id（即使 label 已被改名）")
    func reusesRecordedSessionId() async throws {
        let rex = StatefulRex([
            .init(id: "session:label", label: "LuluBot · A", windows: []),
            .init(id: "session:recorded", label: "被改名", windows: [])
        ])
        let tab = try await RexLauncher.openTab(
            sessionLabel: "LuluBot · A", tabName: "bot-a", command: Self.command,
            recordedSessionId: "session:recorded", run: rex.run
        )
        #expect(tab.sessionId == "session:recorded")
        #expect(rex.calls.contains { $0.first == "new" } == false)
    }

    @Test("记录的 session_id 已失效或未记录时，按 label 精确匹配复用")
    func fallsBackToLabel() async throws {
        let sessions: [StatefulRex.Session] = [
            .init(id: "session:prefix", label: "LuluBot · A2", windows: []),
            .init(id: "session:label", label: "LuluBot · A", windows: [])
        ]
        for recorded in [nil, "session:gone"] {
            let rex = StatefulRex(sessions)
            let tab = try await RexLauncher.openTab(
                sessionLabel: "LuluBot · A", tabName: "bot-a", command: Self.command,
                recordedSessionId: recorded, run: rex.run
            )
            #expect(tab.sessionId == "session:label")
            #expect(rex.calls.contains { $0.first == "new" } == false)
        }
    }

    @Test("tab 已存在时只 focus，不新建")
    func focusesExistingTab() async throws {
        let rex = StatefulRex([.init(id: "session:s", label: "LuluBot · A", windows: [("window:x", "other"), ("window:a", "bot-a")])])
        let tab = try await RexLauncher.openTab(
            sessionLabel: "LuluBot · A", tabName: "bot-a", command: Self.command, recordedSessionId: nil, run: rex.run
        )
        #expect(tab == RexTab(sessionId: "session:s", windowId: "window:a"))
        #expect(rex.calls == [
            ["ls", "--json"],
            ["window", "ls", "-s", "session:s", "--json"],
            ["focus", "-s", "session:s", "window:a"]
        ])
    }

    @Test("session 存在但 tab 不存在时，在该 session 内新建 tab")
    func createsTabInExistingSession() async throws {
        let rex = StatefulRex([.init(id: "session:s", label: "LuluBot · A", windows: [("window:x", "other")])])
        let tab = try await RexLauncher.openTab(
            sessionLabel: "LuluBot · A", tabName: "bot-a", command: Self.command, recordedSessionId: nil, run: rex.run
        )
        #expect(tab == RexTab(sessionId: "session:s", windowId: "window:1"))
        #expect(rex.calls.last == ["window", "new", "-s", "session:s", "bot-a", "--shell=none", "--json", "--"] + Self.command)
    }

    @Test("并发连点同一 Bot 只建出一个 session 和一个 tab")
    func serializesConcurrentOpens() async throws {
        let rex = StatefulRex()
        let opener = RexTabOpener()
        let tabs = try await withThrowingTaskGroup(of: RexTab.self) { group in
            for _ in 0..<5 {
                group.addTask {
                    try await opener.openTab(sessionLabel: "LuluBot · A", tabName: "bot-a", command: Self.command, run: rex.run)
                }
            }
            return try await group.reduce(into: [RexTab]()) { $0.append($1) }
        }
        #expect(Set(tabs).count == 1)
        #expect(rex.sessionLabels == ["LuluBot · A"])
        #expect(rex.calls.filter { $0.first == "new" || $0.prefix(2) == ["window", "new"] }.count == 1)
    }

    @Test("打开后记录 session_id，session 改名后仍复用")
    func recordsSessionId() async throws {
        let rex = StatefulRex([.init(id: "session:s", label: "LuluBot · A", windows: [])])
        let opener = RexTabOpener()
        _ = try await opener.openTab(sessionLabel: "LuluBot · A", tabName: "bot-a", command: Self.command, run: rex.run)
        // 模拟用户在 Rex 中把 session 改名：label 不再匹配，只能靠记录的 id 命中
        let renamed = StatefulRex([.init(id: "session:s", label: "改名了", windows: [])])
        let tab = try await opener.openTab(sessionLabel: "LuluBot · A", tabName: "bot-b", command: Self.command, run: renamed.run)
        #expect(tab.sessionId == "session:s")
        #expect(renamed.calls.contains { $0.first == "new" } == false)
    }

    @Test("列举失败、输出无法解析或新建缺少 window 时抛错（由调用方回退到终端）")
    func throwsOnFailure() async {
        await #expect(throws: (any Error).self) {
            try await RexLauncher.openTab(
                sessionLabel: "L", tabName: "t", command: ["x"], recordedSessionId: nil,
                run: FakeRex([.failure(FakeError())]).run
            )
        }
        await #expect(throws: (any Error).self) {
            try await RexLauncher.openTab(
                sessionLabel: "L", tabName: "t", command: ["x"], recordedSessionId: nil,
                run: FakeRex([.success("unknown command \"ls\"")]).run
            )
        }
        await #expect(throws: (any Error).self) {
            try await RexLauncher.openTab(
                sessionLabel: "L", tabName: "t", command: ["x"], recordedSessionId: nil,
                run: FakeRex([.success(#"{"sessions": []}"#), .success(#"{"session_id": "session:s", "initial_windows": []}"#)]).run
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
