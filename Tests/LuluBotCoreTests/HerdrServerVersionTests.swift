import Foundation
import Testing
@testable import LuluBotCore

@Suite("herdr-core 服务端版本自检")
struct HerdrServerVersionTests {
    @Test("解析 CLI 版本输出：提取版本号并忽略非版本内容")
    func parsesCLIVersionOutput() {
        #expect(HerdrCoreRuntime.parseCLIVersion("hc 0.1.22\n") == "0.1.22")
        #expect(HerdrCoreRuntime.parseCLIVersion("herdr-core 0.2.0-rc.1 (abc1234)") == "0.2.0-rc.1")
        #expect(HerdrCoreRuntime.parseCLIVersion("v0.1.23") == "0.1.23")
        #expect(HerdrCoreRuntime.parseCLIVersion("{}") == nil)
        #expect(HerdrCoreRuntime.parseCLIVersion("") == nil)
    }

    @Test("解析 server status JSON 中的运行版本号")
    func parsesServerStatusVersion() {
        let valid = Data(#"{"pid":123,"version":"0.1.22","live":2}"#.utf8)
        #expect(HerdrCoreRuntime.parseServerStatusVersion(valid) == "0.1.22")
        #expect(HerdrCoreRuntime.parseServerStatusVersion(Data(#"{"version":"  "}"#.utf8)) == nil)
        #expect(HerdrCoreRuntime.parseServerStatusVersion(Data("{}".utf8)) == nil)
        #expect(HerdrCoreRuntime.parseServerStatusVersion(Data("not-json".utf8)) == nil)
    }

    @Test("版本决策：一致或缺失时零操作，不一致或构建不匹配时平滑重启")
    func decidesServerVersionAction() {
        #expect(HerdrCoreRuntime.serverVersionAction(runningVersion: "0.1.22", bundledVersion: "0.1.22") == .none)
        #expect(HerdrCoreRuntime.serverVersionAction(runningVersion: "0.1.21", bundledVersion: "0.1.22") == .restart)
        #expect(HerdrCoreRuntime.serverVersionAction(runningVersion: nil, bundledVersion: "0.1.22") == .none)
        #expect(HerdrCoreRuntime.serverVersionAction(runningVersion: "0.1.22", bundledVersion: nil) == .none)

        let mismatchError = RuntimeExecutionError.commandFailed(
            "herdr-core server status",
            1,
            "core is not current for core build"
        )
        #expect(HerdrCoreRuntime.serverVersionAction(runningVersion: nil, bundledVersion: nil, statusError: mismatchError) == .restart)

        let unrelatedError = RuntimeExecutionError.commandFailed("herdr-core server status", 1, "permission denied")
        #expect(HerdrCoreRuntime.serverVersionAction(runningVersion: nil, bundledVersion: nil, statusError: unrelatedError) == .none)
    }

    @Test("推导 socket 路径：优先读取 core.lock，否则按 XDG_STATE_HOME 或默认 ~/.local/state 拼接")
    func resolvesServerSocketPath() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let xdg = root.appendingPathComponent("state", isDirectory: true)

        let fallback = HerdrCoreRuntime.serverSocketPath(
            sessionName: "lulubot",
            environment: ["XDG_STATE_HOME": xdg.path],
            homeDirectory: root
        )
        #expect(fallback == xdg.appendingPathComponent("herdr-core/lulubot/lulubot.sock").path)

        let sessionDir = xdg.appendingPathComponent("herdr-core/lulubot", isDirectory: true)
        try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)
        let customSock = root.appendingPathComponent("custom.sock").path
        try "\(customSock)\n".write(to: sessionDir.appendingPathComponent("core.lock"), atomically: true, encoding: .utf8)

        let fromLock = HerdrCoreRuntime.serverSocketPath(
            sessionName: "lulubot",
            environment: ["XDG_STATE_HOME": xdg.path],
            homeDirectory: root
        )
        #expect(fromLock == customSock)
    }

    @Test("ensureServerCurrent：无二进制或 daemon 未运行时不拉起也不重启")
    func ensureServerCurrentSkipsWhenUnavailableOrStopped() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let log = root.appendingPathComponent("invocations.log")
        let hc = try makeFakeHC(in: root, log: log, statusJSON: #"{"version":"0.1.21"}"#, cliVersion: "hc 0.1.22")

        // 无二进制
        let missingRuntime = HerdrCoreRuntime(bundledHCPath: root.appendingPathComponent("missing").path, hcCandidatePaths: [])
        #expect(missingRuntime.ensureServerCurrent(sessionName: "test", socketPath: root.appendingPathComponent("test.sock").path) == .none)

        // 有二进制但 socket 不存在（daemon 未运行）：绝不调用 hc 避免误拉起
        let runtime = HerdrCoreRuntime(bundledHCPath: hc.path, hcCandidatePaths: [])
        #expect(runtime.ensureServerCurrent(sessionName: "test", socketPath: root.appendingPathComponent("absent.sock").path) == .none)
        #expect(!FileManager.default.fileExists(atPath: log.path))
    }

    @Test("ensureServerCurrent：版本一致时不重启；版本不一致或 build mismatch 时执行 server restart")
    func ensureServerCurrentRestartsOnlyWhenOutdated() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let sock = root.appendingPathComponent("running.sock")
        FileManager.default.createFile(atPath: sock.path, contents: nil)

        // 1. 版本一致：不触发 restart
        let sameLog = root.appendingPathComponent("same.log")
        let sameHC = try makeFakeHC(in: root, name: "hc-same", log: sameLog, statusJSON: #"{"version":"0.1.22"}"#, cliVersion: "hc 0.1.22")
        let sameRuntime = HerdrCoreRuntime(bundledHCPath: sameHC.path, hcCandidatePaths: [])
        #expect(sameRuntime.ensureServerCurrent(sessionName: "test", socketPath: sock.path) == .none)
        let sameCalls = try String(contentsOf: sameLog, encoding: .utf8)
        #expect(!sameCalls.contains("server restart"))

        // 2. 版本升级（0.1.21 -> 0.1.22）：触发 server restart
        let diffLog = root.appendingPathComponent("diff.log")
        let diffHC = try makeFakeHC(in: root, name: "hc-diff", log: diffLog, statusJSON: #"{"version":"0.1.21"}"#, cliVersion: "hc 0.1.22")
        let diffRuntime = HerdrCoreRuntime(bundledHCPath: diffHC.path, hcCandidatePaths: [])
        #expect(diffRuntime.ensureServerCurrent(sessionName: "test", socketPath: sock.path) == .restart)
        let diffCalls = try String(contentsOf: diffLog, encoding: .utf8)
        #expect(diffCalls.contains("server restart"))

        // 3. status 直接返回 build mismatch 错误：触发 server restart
        let mismatchLog = root.appendingPathComponent("mismatch.log")
        let mismatchHC = try makeFakeHC(
            in: root,
            name: "hc-mismatch",
            log: mismatchLog,
            statusJSON: nil,
            statusStderr: "daemon is not current for core build",
            cliVersion: "hc 0.1.22"
        )
        let mismatchRuntime = HerdrCoreRuntime(bundledHCPath: mismatchHC.path, hcCandidatePaths: [])
        #expect(mismatchRuntime.ensureServerCurrent(sessionName: "test", socketPath: sock.path) == .restart)
        let mismatchCalls = try String(contentsOf: mismatchLog, encoding: .utf8)
        #expect(mismatchCalls.contains("server restart"))
    }

    private func makeFakeHC(
        in dir: URL,
        name: String = "fake-hc",
        log: URL,
        statusJSON: String?,
        statusStderr: String? = nil,
        cliVersion: String
    ) throws -> URL {
        let script = dir.appendingPathComponent(name)
        let statusBody: String
        if let statusJSON {
            statusBody = "printf '%s\\n' '\(statusJSON)'"
        } else {
            let err = statusStderr ?? "error"
            statusBody = "printf '%s\\n' '\(err)' >&2; exit 1"
        }
        let content = """
        #!/bin/sh
        printf '%s\\n' "$*" >> '\(log.path)'
        if [ "$1" = "--version" ]; then
          printf '%s\\n' '\(cliVersion)'
          exit 0
        fi
        if [ "$1" = "server" ] && [ "$2" = "status" ]; then
          \(statusBody)
          exit 0
        fi
        if [ "$1" = "server" ] && [ "$2" = "restart" ]; then
          exit 0
        fi
        exit 0
        """
        try content.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return script
    }
}
