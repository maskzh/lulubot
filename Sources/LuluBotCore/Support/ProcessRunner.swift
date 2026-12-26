import Foundation

/// 子进程与运行时执行错误
public enum RuntimeExecutionError: Error, LocalizedError {
    case binaryNotFound(String)
    case commandFailed(String, Int32, String)
    case timedOut(String, TimeInterval)
    case sessionBlocked(String)
    case initialDeliveryUnconfirmed(String)

    public var errorDescription: String? {
        switch self {
        case .binaryNotFound(let name):
            return L("未找到 `\(name)`，请安装或加入 PATH", "`\(name)` not found; install it or add to PATH")
        case .commandFailed(let cmd, _, let stderr):
            // 只给出子命令与 herdr 的可读信息，完整命令（含投递内容）不展示给用户
            let error = (try? JSONSerialization.jsonObject(with: Data(stderr.utf8)) as? [String: Any])?["error"] as? [String: Any]
            if error?["kind"] as? String == "finished" { return "Agent 已退出，请重试" }
            // 可执行文件路径可能含空格（Herdr Core.app），按程序名定位子命令
            let subcommand = cmd.range(of: "herdr-core ").flatMap { cmd[$0.upperBound...].split(separator: " ").first }.map { " \($0)" } ?? ""
            let message = (error?["message"] as? String) ?? stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return "herdr\(subcommand) 失败：\(message)"
        case .timedOut(let cmd, let seconds):
            return "命令 `\(cmd)` 超过 \(Int(seconds)) 秒未完成，已终止"
        case .sessionBlocked(let botName):
            return "Bot「\(botName)」正在等待你处理，请在对话中回应或打开终端"
        case .initialDeliveryUnconfirmed(let name):
            return "无法确认子代理「\(name)」已收到初始任务，请用 subagent_read 检查该终端"
        }
    }
}

/// 统一子进程执行与 CLI 可执行文件探测工具（消除各模块重复的 PATH 拼接与管道读取逻辑）
public enum ProcessRunner {
    /// macOS GUI 应用默认 PATH 极短，统一补充常见开发者工具路径
    public static var searchPaths: [String] {
        let home = NSHomeDirectory()
        let extra = [
            "\(home)/.local/bin",
            "\(home)/.local/share/mise/shims",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin"
        ]
        let envPaths = (ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":")
            .map(String.init)
        var seen = Set<String>()
        return (extra + envPaths).filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// 按候选路径与标准搜索路径查找可执行文件
    public static func findExecutable(
        _ nameOrPath: String,
        candidates: [String] = [],
        fileManager: FileManager = .default
    ) -> String? {
        if nameOrPath.contains("/"), fileManager.isExecutableFile(atPath: nameOrPath) {
            return nameOrPath
        }
        for path in candidates where fileManager.isExecutableFile(atPath: path) {
            return path
        }
        for dir in searchPaths {
            let full = "\(dir)/\(nameOrPath)"
            if fileManager.isExecutableFile(atPath: full) {
                return full
            }
        }
        return nil
    }

    /// 同步执行子进程并安全并发读取 stdout/stderr（防止大输出写满管道死锁，支持超时终止）
    @discardableResult
    public static func run(
        executable: String,
        arguments: [String] = [],
        cwd: String? = nil,
        timeout: TimeInterval = 15,
        extraEnvironment: [String: String] = [:]
    ) throws -> String {
        #if os(iOS)
        // iOS 不能启动子进程（iOS 端只连远程 server，不执行本机命令）
        throw RuntimeExecutionError.binaryNotFound(executable)
        #else
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let cwd {
            process.currentDirectoryURL = URL(fileURLWithPath: cwd, isDirectory: true)
        }

        var env = ProcessInfo.processInfo.environment
        env["PATH"] = searchPaths.joined(separator: ":")
        env.merge(extraEnvironment) { _, new in new }
        process.environment = env

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try process.run()

        let collector = OutputCollector()
        let group = DispatchGroup()
        // 读取放在独立线程：GCD 全局队列线程被并发的阻塞等待占满时，排队的读取永远轮不到，调用方会卡死在 group.wait()
        for (handle, isStdout) in [(stdoutPipe.fileHandleForReading, true), (stderrPipe.fileHandleForReading, false)] {
            group.enter()
            Foundation.Thread.detachNewThread {
                collector.set(handle.readDataToEndOfFile(), isStdout: isStdout)
                group.leave()
            }
        }

        let commandLine = ([executable] + arguments).joined(separator: " ")
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            _ = exited.wait(timeout: .now() + 1)
            throw RuntimeExecutionError.timedOut(commandLine, timeout)
        }
        group.wait()

        let stdout = String(data: collector.stdout, encoding: .utf8) ?? ""
        let stderr = String(data: collector.stderr, encoding: .utf8) ?? ""
        guard process.terminationStatus == 0 else {
            throw RuntimeExecutionError.commandFailed(
                commandLine,
                process.terminationStatus,
                stderr.isEmpty ? stdout : stderr
            )
        }
        return stdout
        #endif
    }

    /// 异步在后台线程执行子进程，避免阻塞主线程
    @discardableResult
    public static func runAsync(
        executable: String,
        arguments: [String] = [],
        cwd: String? = nil,
        timeout: TimeInterval = 15,
        extraEnvironment: [String: String] = [:]
    ) async throws -> String {
        try await Task.detached(priority: .userInitiated) {
            try run(
                executable: executable,
                arguments: arguments,
                cwd: cwd,
                timeout: timeout,
                extraEnvironment: extraEnvironment
            )
        }.value
    }
}

private final class OutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var stdout = Data()
    private(set) var stderr = Data()

    func set(_ data: Data, isStdout: Bool) {
        lock.lock()
        defer { lock.unlock() }
        if isStdout { stdout = data } else { stderr = data }
    }
}
