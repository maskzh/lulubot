import Foundation
import Testing
@testable import LuluBotCore
@testable import LuluBotKit
@testable import LuluBotServer

@MainActor
@Suite("独立 Tailscale 节点：托管 lulubot-tailnet 辅助进程")
struct TailnetNodeTests {
    /// 假的辅助进程：记下启动参数与启动次数，报告需要登录与运行中；stdin 收到 logout 时记下并退出，关闭时退出
    private func makeFakeHelper() throws -> (URL, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let script = dir.appendingPathComponent("lulubot-tailnet")
        try """
        #!/bin/sh
        dir="$(dirname "$0")"
        echo "$@" > "$dir/args"
        echo launch >> "$dir/launches"
        echo '{"state":"needsLogin","authURL":"https://login.example/a"}'
        echo '{"state":"running","dnsName":"lulubot.tail1.ts.net","address":"100.64.0.1","relay":"hkg","peers":8}'
        while read line; do
          if [ "$line" = logout ]; then echo logout >> "$dir/logouts"; exit 0; fi
        done
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return (script, dir)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<150 where !condition() {
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// 假辅助进程报告的运行中状态
    private let runningInfo = TailnetNodeInfo(dnsName: "lulubot.tail1.ts.net", address: "100.64.0.1", relay: "hkg", peerCount: 8)

    @Test("状态行解析：需要登录、运行中（含连接详情）、出错；无法识别的行忽略")
    func parsesStatusLines() {
        #expect(TailnetNode.status(fromLine: #"{"state":"needsLogin","authURL":"https://login.example/a"}"#) == .needsLogin(authURL: "https://login.example/a"))
        #expect(TailnetNode.status(fromLine: #"{"state":"running","dnsName":"lulubot.tail1.ts.net"}"#) == .running(TailnetNodeInfo(dnsName: "lulubot.tail1.ts.net")))
        let line = #"{"state":"running","dnsName":"a.ts.net","address":"100.64.0.1","relay":"hkg","peers":8,"keyExpiry":"2027-06-04T00:00:00Z"}"#
        #expect(TailnetNode.status(fromLine: line) == .running(TailnetNodeInfo(
            dnsName: "a.ts.net", address: "100.64.0.1", keyExpiry: Date(timeIntervalSince1970: 1_812_067_200), relay: "hkg", peerCount: 8
        )))
        #expect(TailnetNode.status(fromLine: #"{"state":"error","message":"boom"}"#) == .failed("boom"))
        #expect(TailnetNode.status(fromLine: "not json") == nil)
    }

    @Test("辅助进程报告的连入设备转成日志；其他行不是连接日志")
    func parsesConnectionLines() {
        #expect(TailnetNode.connectionLog(fromLine: #"{"event":"connection","node":"iphone-air","address":"100.64.0.9"}"#)
            == "Tailscale 节点：iphone-air（100.64.0.9）连入")
        #expect(TailnetNode.connectionLog(fromLine: #"{"state":"running","dnsName":"a.ts.net"}"#) == nil)
        #expect(TailnetNode.status(fromLine: #"{"event":"connection","node":"iphone-air","address":"100.64.0.9"}"#) == nil)
    }

    @Test("按配置启动辅助进程并跟随它报告的状态；关闭后结束进程")
    func managesHelperProcess() async throws {
        let (script, dir) = try makeFakeHelper()
        defer { try? FileManager.default.removeItem(at: dir) }
        let node = TailnetNode(executableURL: script, stateDirectory: dir.appendingPathComponent("state"))
        node.apply(TailnetNode.Config(hostname: "lulubot", tags: ["tag:lulubot"], targetPort: 7788))
        try await waitUntil { node.status == .running(runningInfo) }
        #expect(node.status == .running(runningInfo))
        let args = try String(contentsOf: dir.appendingPathComponent("args"), encoding: .utf8)
        #expect(args.contains("--hostname lulubot"))
        #expect(args.contains("--tags tag:lulubot"))
        #expect(args.contains("--target 127.0.0.1:7788"))
        #expect(args.contains("--plain-port 7788"))
        #expect(args.contains("--state-dir \(dir.appendingPathComponent("state").path)"))

        node.apply(nil)
        #expect(node.status == .disabled)
        try await waitUntil { !node.isRunning }
        #expect(!node.isRunning)
    }

    @Test("退出登录：让辅助进程退出登录，随后立即重新拉起等待登录")
    func logoutRelaunchesHelper() async throws {
        let (script, dir) = try makeFakeHelper()
        defer { try? FileManager.default.removeItem(at: dir) }
        let node = TailnetNode(executableURL: script, stateDirectory: dir.appendingPathComponent("state"))
        node.apply(TailnetNode.Config(hostname: "lulubot", tags: [], targetPort: 7788))
        try await waitUntil { node.status == .running(runningInfo) }
        node.logout()
        let launches = dir.appendingPathComponent("launches")
        try await waitUntil { ((try? String(contentsOf: launches, encoding: .utf8)) ?? "").split(separator: "\n").count == 2 }
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("logouts").path))
        #expect(((try? String(contentsOf: launches, encoding: .utf8)) ?? "").split(separator: "\n").count == 2)
        try await waitUntil { node.status == .running(runningInfo) }
        #expect(node.status == .running(runningInfo))
        node.apply(nil)
    }

    @Test("找不到辅助进程时报告失败")
    func missingHelperFails() {
        let node = TailnetNode(executableURL: nil, stateDirectory: FileManager.default.temporaryDirectory)
        node.apply(TailnetNode.Config(hostname: "lulubot", tags: [], targetPort: 7788))
        guard case .failed = node.status else {
            Issue.record("应为失败：\(node.status)")
            return
        }
    }

    @Test("远程访问选独立节点：只在回环上监听并托管节点，客户端可查询节点状态")
    func serverRunsNodeForRemoteAccess() async throws {
        let (script, dir) = try makeFakeHelper()
        let root = dir.appendingPathComponent("home", isDirectory: true)
        let socketURL = URL(fileURLWithPath: "/tmp/lulubot-test-\(UUID().uuidString.prefix(8)).sock")
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(at: socketURL)
        }
        let store = BotStore(rootURL: root)
        try store.bootstrap()
        let dispatcher = BotDispatcher(
            store: store,
            runtime: HerdrCoreRuntime(bundledHCPath: "/nonexistent", hcCandidatePaths: []),
            helpers: LuluBotHelpers(mcpPath: "/opt/lulubot-mcp", memoryPath: "/opt/ai-memory")
        )
        // 用随机高位端口，避免与本机正在运行的 server（7788）冲突
        let port = Int.random(in: 40000...60000)
        let server = EngineServer(
            engine: BotEngine(store: store, dispatcher: dispatcher), socketURL: socketURL, build: "test",
            remoteAccessPort: port, tailnetExecutableURL: script
        )
        try server.start()
        var settings = server.engine.featureSettings
        settings.enableRemoteAccess = true
        settings.remoteAccessMethod = .tailnetNode
        server.engine.updateFeatureSettings(settings)
        #expect(server.webSocketPort == port)

        let app = EngineClient(socketURL: socketURL, serverURL: nil, kind: .tool)
        app.start()
        defer { app.stop() }
        #expect(await app.waitUntilReady(timeout: .seconds(3)))
        try await waitUntil { server.tailnet.status == .running(runningInfo) }
        guard case .tailnetStatus(let status) = try await app.request(.tailnetStatus) else {
            Issue.record("应答不是节点状态")
            return
        }
        #expect(status == .running(runningInfo))

        settings.enableRemoteAccess = false
        server.engine.updateFeatureSettings(settings)
        #expect(server.webSocketPort == nil)
        #expect(server.tailnet.status == .disabled)
    }
}
