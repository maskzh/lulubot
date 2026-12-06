import Foundation
import LuluBotCore

/// 独立 Tailscale 节点：托管 lulubot-tailnet 辅助进程，它在 tailnet 上以 HTTPS（443）接收连接并转给本机回环监听
@MainActor
final class TailnetNode {
    struct Config: Equatable {
        var hostname: String
        var tags: [String]
        /// 转发目标：本机回环 WebSocket 监听的端口
        var targetPort: Int
    }

    /// 辅助进程的文件名
    static let executableName = "lulubot-tailnet"
    /// 辅助进程意外退出后重启的等待时间
    static let restartDelay: Duration = .seconds(5)

    private(set) var status: TailnetStatus = .disabled
    private let executableURL: URL?
    private let stateDirectory: URL
    private var config: Config?
    private var process: Process?
    /// 辅助进程的 stdin：关闭即让它退出
    private var input: Pipe?
    private var restartTask: Task<Void, Never>?
    /// 已让辅助进程退出登录：它退出后立即重新拉起等待登录
    private var isLoggingOut = false

    init(executableURL: URL?, stateDirectory: URL) {
        self.executableURL = executableURL
        self.stateDirectory = stateDirectory
    }

    var isRunning: Bool { process?.isRunning == true }

    /// 辅助进程的位置：App 包内在 `Contents/Helpers`（server 在 `Contents/MacOS`），Linux 与开发构建在 server 同目录
    static var defaultExecutableURL: URL? {
        guard let directory = Bundle.main.executableURL?.resolvingSymlinksInPath().deletingLastPathComponent() else { return nil }
        return [
            directory.deletingLastPathComponent().appendingPathComponent("Helpers/\(executableName)"),
            directory.appendingPathComponent(executableName)
        ].first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// 按配置启动、重启或停止（nil 为停止）；配置没变时不动
    func apply(_ next: Config?) {
        guard next != config else { return }
        stopProcess()
        config = next
        guard next != nil else {
            status = .disabled
            return
        }
        launch()
    }

    /// 解析辅助进程输出的一行状态 JSON，无法识别时返回 nil
    nonisolated static func status(fromLine line: String) -> TailnetStatus? {
        guard let data = line.data(using: .utf8),
              let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let state = fields["state"] as? String else { return nil }
        switch state {
        case "needsLogin": return (fields["authURL"] as? String).map { .needsLogin(authURL: $0) }
        case "running":
            guard let dnsName = fields["dnsName"] as? String else { return nil }
            let relay = (fields["relay"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let keyExpiry = (fields["keyExpiry"] as? String).flatMap { try? Date($0, strategy: .iso8601) }
            return .running(TailnetNodeInfo(
                dnsName: dnsName, address: fields["address"] as? String, keyExpiry: keyExpiry, relay: relay, peerCount: fields["peers"] as? Int
            ))
        case "error": return .failed(fields["message"] as? String ?? "")
        default: return nil
        }
    }

    /// 退出登录：节点从 tailnet 注销，随后重新拉起等待再次登录
    func logout() {
        guard let input, process != nil else { return }
        isLoggingOut = true
        status = .starting
        try? input.fileHandleForWriting.write(contentsOf: Data("logout\n".utf8))
    }

    /// 辅助进程报告的连入设备转成一行日志，不是连接报告时返回 nil
    nonisolated static func connectionLog(fromLine line: String) -> String? {
        guard let data = line.data(using: .utf8),
              let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              fields["event"] as? String == "connection" else { return nil }
        let node = fields["node"] as? String ?? "?"
        let address = fields["address"] as? String ?? "?"
        return "Tailscale 节点：\(node)（\(address)）连入"
    }

    private func launch() {
        guard let config else { return }
        guard let executableURL, FileManager.default.isExecutableFile(atPath: executableURL.path) else {
            status = .failed(L("找不到 \(Self.executableName)", "\(Self.executableName) not found"))
            return
        }
        try? FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: true)
        let process = Process()
        process.executableURL = executableURL
        // 节点另在同一端口提供明文连接，兼容用 IP:端口 连接的旧客户端
        var arguments = [
            "--state-dir", stateDirectory.path, "--hostname", config.hostname,
            "--target", "127.0.0.1:\(config.targetPort)", "--plain-port", "\(config.targetPort)"
        ]
        if !config.tags.isEmpty { arguments += ["--tags", config.tags.joined(separator: ",")] }
        process.arguments = arguments
        let output = Pipe()
        let input = Pipe()
        process.standardOutput = output
        process.standardInput = input
        process.standardError = FileHandle.nullDevice
        // Process 不是 Sendable，回调里按标识认领是不是当前进程
        let processId = ObjectIdentifier(process)
        output.fileHandleForReading.readabilityHandler = Self.outputHandler { [weak self] status in
            Task { @MainActor in
                guard let self, self.process.map(ObjectIdentifier.init) == processId else { return }
                self.status = status
            }
        }
        process.terminationHandler = Self.terminationHandler { [weak self] code in
            Task { @MainActor in self?.processDidExit(processId, code: code) }
        }
        do {
            try process.run()
        } catch {
            status = .failed(error.localizedDescription)
            return
        }
        self.process = process
        self.input = input
        status = .starting
    }

    private func processDidExit(_ processId: ObjectIdentifier, code: Int32) {
        guard process.map(ObjectIdentifier.init) == processId else { return }
        process = nil
        input = nil
        if isLoggingOut {
            isLoggingOut = false
            launch()
            return
        }
        if case .failed = status {} else {
            status = .failed(L("\(Self.executableName) 已退出（\(code)）", "\(Self.executableName) exited (\(code))"))
        }
        // 意外退出：稍后按当前配置重启
        let expected = config
        restartTask = Task { [weak self] in
            try? await Task.sleep(for: Self.restartDelay)
            guard !Task.isCancelled, let self, self.process == nil, self.config == expected else { return }
            self.launch()
        }
    }

    private func stopProcess() {
        restartTask?.cancel()
        restartTask = nil
        isLoggingOut = false
        let running = process
        process = nil
        try? input?.fileHandleForWriting.close()
        input = nil
        running?.terminate()
    }

    // 下面两个回调在后台队列执行，必须在非隔离上下文里创建，否则闭包被推断为主线程隔离，运行时检查会终止进程

    private nonisolated static func outputHandler(onStatus: @escaping @Sendable (TailnetStatus) -> Void) -> @Sendable (FileHandle) -> Void {
        let buffer = LineBuffer()
        return { handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            for line in buffer.append(data) {
                if let status = status(fromLine: line) { onStatus(status) }
                if let log = connectionLog(fromLine: line) { print(log) }
            }
        }
    }

    private nonisolated static func terminationHandler(onExit: @escaping @Sendable (Int32) -> Void) -> @Sendable (Process) -> Void {
        { onExit($0.terminationStatus) }
    }
}

/// 把分块到达的输出拼成完整的行
private final class LineBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = Data()

    func append(_ data: Data) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        pending.append(data)
        var lines: [String] = []
        while let newline = pending.firstIndex(of: UInt8(ascii: "\n")) {
            lines.append(String(decoding: pending[pending.startIndex..<newline], as: UTF8.self))
            pending.removeSubrange(pending.startIndex...newline)
        }
        return lines
    }
}
