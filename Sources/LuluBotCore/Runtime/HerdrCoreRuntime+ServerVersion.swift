import Foundation

extension HerdrCoreRuntime {
    /// 探活运行中 herdr-core 版本的单次命令超时（秒）
    private static let serverCheckTimeout: TimeInterval = 5
    /// herdr-core 状态目录下记录 socket 路径的锁文件名
    private static let coreLockFileName = "core.lock"
    /// herdr-core 状态目录在 XDG 状态根目录下的子目录名
    private static let stateDirectoryName = "herdr-core"

    /// `ensureServerCurrent` 对运行中 herdr-core 的检查结论
    public enum ServerVersionAction: Equatable, Sendable {
        /// 无需操作：未找到程序、daemon 未运行，或运行版本已与内置版本一致
        case none
        /// 需要平滑重启 core（保留运行中的终端程序）
        case restart
    }

    /// 解析 `herdr-core --version` 输出中的语义版本号（如 `"hc 0.1.22"` → `"0.1.22"`）
    static func parseCLIVersion(_ output: String) -> String? {
        for raw in output.split(whereSeparator: \.isWhitespace) {
            let token = raw.hasPrefix("v") || raw.hasPrefix("V") ? raw.dropFirst() : raw
            guard let first = token.first, first.isASCII, first.isNumber else { continue }
            return String(token)
        }
        return nil
    }

    /// 解析 `herdr-core server status --json` 中的运行中服务端版本号
    static func parseServerStatusVersion(_ data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = (object["version"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !version.isEmpty else {
            return nil
        }
        return version
    }

    /// 根据运行中版本、内置版本与状态查询错误决定是否需要平滑重启 herdr-core
    static func serverVersionAction(
        runningVersion: String?,
        bundledVersion: String?,
        statusError: Error? = nil
    ) -> ServerVersionAction {
        if let statusError, isBuildMismatchError(statusError) {
            return .restart
        }
        guard let runningVersion, !runningVersion.isEmpty,
              let bundledVersion, !bundledVersion.isEmpty else {
            return .none
        }
        return runningVersion == bundledVersion ? .none : .restart
    }

    /// 推导指定会话空间下 herdr-core 的 unix socket 路径（优先读取 `core.lock`）
    static func serverSocketPath(
        sessionName: String = HerdrCoreRuntime.coreSessionName,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true),
        fileManager: FileManager = .default
    ) -> String {
        let stateBase: URL
        if let xdg = environment["XDG_STATE_HOME"], !xdg.isEmpty {
            stateBase = URL(fileURLWithPath: xdg, isDirectory: true)
        } else {
            stateBase = homeDirectory.appendingPathComponent(".local/state", isDirectory: true)
        }
        let sessionDir = stateBase
            .appendingPathComponent(stateDirectoryName, isDirectory: true)
            .appendingPathComponent(sessionName, isDirectory: true)
        let lockURL = sessionDir.appendingPathComponent(coreLockFileName)
        if fileManager.fileExists(atPath: lockURL.path),
           let content = try? String(contentsOf: lockURL, encoding: .utf8) {
            let locked = content.trimmingCharacters(in: .whitespacesAndNewlines)
            if !locked.isEmpty { return locked }
        }
        return sessionDir.appendingPathComponent("\(sessionName).sock").path
    }

    /// 启动前核对已在运行的 herdr-core 与内置版本是否一致：
    /// 未找到二进制、daemon 未运行或版本一致时零操作；版本不一致或触发构建不匹配时执行 `server restart`（保留运行中会话）。
    @discardableResult
    public func ensureServerCurrent(
        sessionName: String = HerdrCoreRuntime.coreSessionName,
        socketPath: String? = nil,
        fileManager: FileManager = .default
    ) -> ServerVersionAction {
        guard let hc = resolveHCBinary(fileManager: fileManager) else { return .none }
        let resolvedSocket = socketPath ?? Self.serverSocketPath(sessionName: sessionName, fileManager: fileManager)
        guard fileManager.fileExists(atPath: resolvedSocket) else { return .none }

        let env = ["HC_SESSION": sessionName]
        let runningVersion: String?
        let statusError: Error?
        do {
            let output = try ProcessRunner.run(
                executable: hc,
                arguments: ["server", "status", "--json"],
                timeout: Self.serverCheckTimeout,
                extraEnvironment: env
            )
            runningVersion = Self.parseServerStatusVersion(Data(output.utf8))
            statusError = nil
        } catch {
            runningVersion = nil
            statusError = error
        }

        let bundledVersion: String?
        if statusError == nil {
            let output = try? ProcessRunner.run(
                executable: hc,
                arguments: ["--version"],
                timeout: Self.serverCheckTimeout,
                extraEnvironment: env
            )
            bundledVersion = output.flatMap(Self.parseCLIVersion)
        } else {
            bundledVersion = nil
        }

        let action = Self.serverVersionAction(
            runningVersion: runningVersion,
            bundledVersion: bundledVersion,
            statusError: statusError
        )
        if action == .restart {
            _ = try? ProcessRunner.run(
                executable: hc,
                arguments: ["server", "restart"],
                timeout: Self.controlCommandTimeout,
                extraEnvironment: env
            )
        }
        return action
    }
}
