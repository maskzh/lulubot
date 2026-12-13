import CryptoKit
import Foundation

/// 运行时执行错误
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

/// herdr-core `send` 回执：消息送进去那一刻的 turn 与终端状态（忙时为 "working"，空闲时为 "idle"；旧版可能没有状态）
public struct HerdrSendReceipt: Equatable, Sendable {
    public let turn: Int?
    public let status: String?

    public init(turn: Int?, status: String?) {
        self.turn = turn
        self.status = status
    }
}

/// herdr-core 中由 Bot 启动的编码子 Agent 终端快照
public struct SubagentTerminalInfo: Codable, Equatable, Sendable, Identifiable {
    public var id: String { name }
    public var elapsed: SubagentElapsed?
    public var name: String
    public var address: String?
    public var agentId: String
    public var parentSessionName: String?
    public var cwd: String
    public var isLive: Bool
    public var status: BotRuntimeStatus
    public var reason: String?
    public var turn: Int?

    public init(
        name: String,
        address: String? = nil,
        agentId: String,
        parentSessionName: String? = nil,
        cwd: String,
        isLive: Bool,
        status: BotRuntimeStatus,
        reason: String? = nil,
        turn: Int? = nil
    ) {
        self.name = name
        self.address = address
        self.agentId = agentId
        self.parentSessionName = parentSessionName
        self.cwd = cwd
        self.isLive = isLive
        self.status = status
        self.reason = reason
        self.turn = turn
    }
}

/// 基于 herdr-core（hc）的 Agent 会话运行时：状态完全来自 herdr（程序上报的 OSC 7501），
/// 以独立 HC_SESSION 与用户自己的 hc 会话隔离
public final class HerdrCoreRuntime: @unchecked Sendable {
    /// 默认数据目录使用的 herdr 会话空间名
    static let defaultCoreSessionName = "lulubot"
    public static let coreSessionName = coreSessionName(environment: ProcessInfo.processInfo.environment)

    /// herdr 会话空间按数据目录区分：herdr-core 常驻且终端继承它启动时的环境，
    /// 共用时自定义目录（测试实例）拉起的 herdr-core 会把 LULUBOT_HOME 带进默认目录 Bot 的终端，让其 MCP 连错 server
    static func coreSessionName(environment: [String: String]) -> String {
        guard let home = environment[BotStore.homeEnvName], !home.isEmpty else { return defaultCoreSessionName }
        let digest = SHA256.hash(data: Data(home.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
        return "\(defaultCoreSessionName)-\(digest)"
    }
    static let bundledHCRelativePath = "Contents/Helpers/Herdr Core.app/Contents/MacOS/herdr-core"
    /// LuluBot 启动的终端都带此标签，便于订阅事件
    public static let terminalLabel = "lulubot=1"
    /// 记录启动终端时 LuluBot 构建标识的标签名
    public static let buildLabelKey = "lulubot_build"
    /// 子 Agent 终端标签前缀
    public static let subagentKindLabel = "lulubot_kind=subagent"
    public static let parentLabelKey = "lulubot_parent"
    public static let agentLabelKey = "lulubot_agent"

    private static let defaultTailLines = 80
    static let controlCommandTimeout: TimeInterval = 15
    /// 启动后等待 Agent 就绪的最长时间
    private static let sessionReadyWaitSeconds: TimeInterval = 10
    private static let sessionReadyPollMillis: UInt64 = 300
    /// 不上报状态的程序（如 Codex）只能估计启动时间
    private static let unreportedStartupWaitSeconds: TimeInterval = 4
    /// 代为确认信任提示的最多次数
    private static let trustPromptMaxAttempts = 3
    /// 信任提示出现后等待其可接受输入的时间
    private static let trustPromptSettleMillis: UInt64 = 1200
    /// 终端仍在启动时投递的最长重试时间
    private static let startingRetrySeconds: TimeInterval = 30

    private let bundledHCPath: String?
    private let hcCandidatePaths: [String]?
    /// 正在代为确认启动信任提示的终端：期间的阻塞不提醒用户
    private let autoConfirming = NSLock()
    private var autoConfirmingTerminals: Set<String> = []
    /// 代为确认结束（无论成败）时回调终端名，供重新判定是否需要提醒
    public var onAutoConfirmEnded: (@Sendable (String) -> Void)?

    public init(
        bundledHCPath: String? = HerdrCoreRuntime.defaultBundledHCPath(),
        hcCandidatePaths: [String]? = nil
    ) {
        self.bundledHCPath = bundledHCPath
        self.hcCandidatePaths = hcCandidatePaths
    }

    public static func defaultBundledHCPath(bundleURL: URL = Bundle.main.bundleURL) -> String? {
        guard bundleURL.pathExtension == "app" else { return nil }
        return bundleURL.appendingPathComponent(bundledHCRelativePath).path
    }

    public func resolveHCBinary(fileManager: FileManager = .default) -> String? {
        if let bundledHCPath, fileManager.isExecutableFile(atPath: bundledHCPath) {
            return bundledHCPath
        }
        if let explicit = hcCandidatePaths {
            return explicit.first { fileManager.isExecutableFile(atPath: $0) }
        }
        return ProcessRunner.findExecutable("hc", fileManager: fileManager)
    }

    /// 是否正在代为确认该终端的启动信任提示
    public func isAutoConfirming(_ terminalName: String) -> Bool {
        autoConfirming.withLock { autoConfirmingTerminals.contains(terminalName) }
    }

    public func isAvailable() -> Bool {
        resolveHCBinary() != nil
    }

    // MARK: - 会话

    /// 确保 Bot 的 Agent 在终端中运行；Agent 启动时上报目录信任确认的，代为确认（见 ExternalAgent.startupTrustPrompt）。
    /// App 升级后 herdr 里的会话不会自己重启（其中的 lulubot-mcp 仍是旧代码）：构建标识不一致且空闲时换成新版本，忙时先沿用。
    /// 返回本次是否新启动或重启了会话（复用存活会话返回 false）。
    @discardableResult
    public func ensureSession(for bot: Bot, command: [String], trustPrompt: StartupTrustPrompt? = nil, buildId: String? = nil) async throws -> Bool {
        let status = await queryStatus(for: bot)
        if status.state != .offline {
            guard let buildId, status.buildId != buildId, status.state == .idle else { return false }
            _ = try? runHC(["kill", bot.herdrSessionName], cwd: nil)
        }
        guard !command.isEmpty else { throw RuntimeExecutionError.binaryNotFound("agent") }
        // 上次结束的同名终端会占用名字，先移除
        _ = try? runHC(["rm", bot.herdrSessionName], cwd: nil)
        var labels = ["--label", Self.terminalLabel]
        if let buildId { labels += ["--label", "\(Self.buildLabelKey)=\(buildId)"] }
        let args = [
            "run", "--bg", "--name", bot.herdrSessionName, "--cwd", bot.workspacePath, "--no-parent"
        ] + labels + ["--"] + command
        try runHC(args, cwd: bot.workspacePath)
        await waitUntilReady(terminalName: bot.herdrSessionName, trustPrompt: trustPrompt)
        return true
    }

    /// 投递一条消息，回执带消息送进去时的 turn 与终端状态（herdr 未给出时为 nil）
    @discardableResult
    public func dispatch(to bot: Bot, message: String) async throws -> HerdrSendReceipt {
        do {
            let output = try await runHCWhenSettled(["send", bot.herdrSessionName, message], cwd: bot.workspacePath)
            let record = try? JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any]
            return HerdrSendReceipt(turn: record?["turn"] as? Int, status: record?["status"] as? String)
        } catch {
            // 正在等待用户处理（提问 / 授权 / 登录），交给界面上的处理卡片
            throw Self.isBlockedError(error) ? RuntimeExecutionError.sessionBlocked(bot.name) : error
        }
    }

    // MARK: - 编码子 Agent 生命周期（由 Bot 通过 herdr-core 编排）

    /// 生成合法的 herdr 子 Agent 终端名（1–32 位，仅含 a-z 0-9 - _）
    public static func makeSubagentTerminalName(label: String?, randomSuffix: String? = nil) -> String {
        let suffix = (randomSuffix ?? String(UUID().uuidString.prefix(4))).lowercased()
            .filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        let safeSuffix = suffix.isEmpty ? "0001" : String(suffix.prefix(6))
        let rawSlug = (label ?? "task").luluBotSlug(fallback: "task")
            .replacingOccurrences(of: ".", with: "-")
        let allowed = rawSlug.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
        let cleanSlug = allowed.trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
        let prefix = "sub-"
        let maxSlugLen = max(1, 32 - prefix.count - 1 - safeSuffix.count)
        let finalSlug = String((cleanSlug.isEmpty ? "task" : cleanSlug).prefix(maxSlugLen))
            .trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
        let body = finalSlug.isEmpty ? "task" : finalSlug
        return "\(prefix)\(body)-\(safeSuffix)"
    }

    /// 在目标目录启动编码子 Agent 并等待就绪（自动确认 Claude Code 等目录信任弹窗）
    public func startSubagent(
        name: String,
        cwd: String,
        parentSessionName: String,
        agentId: String,
        command: [String],
        trustPrompt: StartupTrustPrompt? = nil
    ) async throws {
        guard !command.isEmpty else { throw RuntimeExecutionError.binaryNotFound("agent") }
        _ = try? runHC(["rm", name], cwd: nil)
        let labels = [
            "--label", Self.terminalLabel,
            "--label", Self.subagentKindLabel,
            "--label", "\(Self.parentLabelKey)=\(parentSessionName)",
            "--label", "\(Self.agentLabelKey)=\(agentId)"
        ]
        let argsWithParent = [
            "run", "--bg", "--name", name, "--cwd", cwd,
            "--parent", parentSessionName, "--no-notify"
        ] + labels + ["--"] + command
        do {
            try runHC(argsWithParent, cwd: cwd)
        } catch {
            // 父会话未在 herdr 中运行（如单测或独立调用）时退化为 --no-parent，仍保留 lulubot_parent 标签归属
            let fallbackArgs = [
                "run", "--bg", "--name", name, "--cwd", cwd,
                "--no-parent"
            ] + labels + ["--"] + command
            try runHC(fallbackArgs, cwd: cwd)
        }
        await waitUntilReady(terminalName: name, trustPrompt: trustPrompt)
    }

    public func dispatchToTerminal(name: String, message: String, cwd: String?, force: Bool = false) async throws {
        if force {
            try runHC(["send", "--force", name, message], cwd: cwd)
        } else {
            _ = try await runHCWhenSettled(["send", name, message], cwd: cwd)
        }
    }

    public func queryTerminalStatus(name: String) async -> BotRuntimeStatus {
        guard let hc = resolveHCBinary() else { return .offline }
        guard let output = try? await ProcessRunner.runAsync(
            executable: hc,
            arguments: ["get", name, "--json"],
            timeout: Self.controlCommandTimeout,
            extraEnvironment: ["HC_SESSION": Self.coreSessionName]
        ) else {
            return .offline
        }
        return Self.parseTerminalRecord(Data(output.utf8))
    }

    public func getSubagentInfo(name: String) async -> SubagentTerminalInfo? {
        guard let hc = resolveHCBinary() else { return nil }
        guard let output = try? await ProcessRunner.runAsync(
            executable: hc,
            arguments: ["get", name, "--json"],
            timeout: Self.controlCommandTimeout,
            extraEnvironment: ["HC_SESSION": Self.coreSessionName]
        ) else {
            return nil
        }
        return Self.parseSubagentRecord(Data(output.utf8))
    }

    public func listSubagents(parentSessionName: String? = nil, includeFinished: Bool = true) async -> [SubagentTerminalInfo] {
        guard let hc = resolveHCBinary() else { return [] }
        var args = ["ls", "--json", "--label", Self.subagentKindLabel]
        if includeFinished {
            args.insert("--all", at: 1)
        }
        if let parentSessionName, !parentSessionName.isEmpty {
            args += ["--label", "\(Self.parentLabelKey)=\(parentSessionName)"]
        }
        guard let output = try? await ProcessRunner.runAsync(
            executable: hc,
            arguments: args,
            timeout: Self.controlCommandTimeout,
            extraEnvironment: ["HC_SESSION": Self.coreSessionName]
        ) else {
            return []
        }
        return Self.parseSubagentList(Data(output.utf8), fallbackParent: parentSessionName)
    }

    /// 阻塞等待指定终端结束本轮 / 阻塞 / 退出 / 超时（返回 herdr-core wait JSON）
    public func waitTerminal(name: String, timeoutSeconds: Int = 180) async throws -> String {
        guard let hc = resolveHCBinary() else { throw RuntimeExecutionError.binaryNotFound("hc") }
        return try await ProcessRunner.runAsync(
            executable: hc,
            arguments: ["wait", name, "--timeout", "\(timeoutSeconds)", "--json"],
            timeout: TimeInterval(timeoutSeconds + 15),
            extraEnvironment: ["HC_SESSION": Self.coreSessionName]
        )
    }

    /// 阻塞等待父终端下的子 Agent（mode: "any" | "all"）
    public func waitChildren(parentSessionName: String, mode: String = "any", timeoutSeconds: Int = 180) async throws -> String {
        guard let hc = resolveHCBinary() else { throw RuntimeExecutionError.binaryNotFound("hc") }
        let resolvedMode = mode == "all" ? "all" : "any"
        return try await ProcessRunner.runAsync(
            executable: hc,
            arguments: ["wait", "--children", resolvedMode, "--timeout", "\(timeoutSeconds)", "--json", parentSessionName],
            timeout: TimeInterval(timeoutSeconds + 15),
            extraEnvironment: ["HC_SESSION": Self.coreSessionName]
        )
    }

    public func readTerminalOutput(name: String, lines: Int = 100) async -> String? {
        guard let hc = resolveHCBinary() else { return nil }
        let count = max(0, lines)
        return try? await ProcessRunner.runAsync(
            executable: hc,
            arguments: ["read", name, "--lines", "\(count)"],
            timeout: Self.controlCommandTimeout,
            extraEnvironment: ["HC_SESSION": Self.coreSessionName]
        )
    }

    public func interruptTerminal(name: String, timeoutSeconds: Int = 3) throws {
        try runHC(["interrupt", "--timeout", "\(timeoutSeconds)", name], cwd: nil)
    }

    public func stopTerminal(name: String) {
        _ = try? runHC(["kill", name], cwd: nil)
        _ = try? runHC(["rm", name], cwd: nil)
    }

    public func attachShellCommand(forTerminal name: String) -> String {
        let hc = resolveHCBinary() ?? "hc"
        return "HC_SESSION=\(Self.coreSessionName) '\(hc)' attach \(name); exit"
    }

    /// 不经 shell 直接运行的 attach 命令（供 Rex 等直接执行 argv 的终端使用）
    public func attachArguments(forTerminal name: String) -> [String] {
        ["/usr/bin/env", "HC_SESSION=\(Self.coreSessionName)", resolveHCBinary() ?? "hc", "attach", name]
    }

    /// herdr 在终端输出稳定前拒绝输入（Agent 刚启动时）：稍后重试，超时后抛出原错误
    func runHCWhenSettled(_ arguments: [String], cwd: String?) async throws -> String {
        let deadline = Date().addingTimeInterval(Self.startingRetrySeconds)
        while true {
            do {
                return try runHC(arguments, cwd: cwd)
            } catch where Self.isStillStartingError(error) && Date() < deadline {
                try await Task.sleep(for: .milliseconds(Self.sessionReadyPollMillis))
            }
        }
    }

    /// 回答阻塞中的提问：即使程序处于 blocked 也键入
    public func answer(bot: Bot, text: String) throws {
        try runHC(["send", "--force", bot.herdrSessionName, text], cwd: bot.workspacePath)
    }

    /// 按键（如批准 enter、拒绝 esc）
    public func pressKeys(bot: Bot, keys: [String]) throws {
        try runHC(["keys", bot.herdrSessionName] + keys, cwd: bot.workspacePath)
    }

    /// 「立即发送」：插话送进队列后，按 Agent 的补键序列催促立刻处理。
    /// 投递已经成功，补键失败只放弃催促，不影响任务本身
    public func sendNow(to bot: Bot, integration: AgentIntegration) async {
        for step in SendNowPlan.plan(for: integration).steps {
            switch step {
            case .waitForQueue:
                try? await Task.sleep(for: .milliseconds(SendNow.queueSettleMilliseconds))
            case .press(let keys):
                try? pressKeys(bot: bot, keys: keys)
            case .waitUntilIdle:
                await waitUntilIdle(bot: bot)
            }
        }
    }

    /// 等终端退出 working（最多 `SendNow.idleTimeoutSeconds`）
    private func waitUntilIdle(bot: Bot) async {
        let deadline = Date().addingTimeInterval(SendNow.idleTimeoutSeconds)
        while Date() < deadline {
            if await queryStatus(for: bot).state != .working { return }
            try? await Task.sleep(for: .milliseconds(SendNow.idlePollMilliseconds))
        }
    }

    /// 通过 herdr-core interrupt 向运行中的 Agent 终端发送停止中断键（不杀掉会话，便于继续对话）
    public func interrupt(bot: Bot, timeoutSeconds: Int = 3) throws {
        try runHC(["interrupt", "--timeout", "\(timeoutSeconds)", bot.herdrSessionName], cwd: bot.workspacePath)
    }

    /// 结束 Bot 的 Agent 并移除终端
    /// 鹿鹿完全退出时停止 herdr-core（只作用于鹿鹿自己的会话空间）：Bot 程序随之结束，下次启动按会话 ID 恢复。
    /// 不走「版本不一致就重启 core 再试」的重试，避免退出时反而把 core 拉起来
    public func stopServer() {
        _ = try? runHC(["server", "stop"], cwd: nil, allowServerRestartRetry: false)
    }

    public func stop(bot: Bot) {
        _ = try? runHC(["kill", bot.herdrSessionName], cwd: nil)
        _ = try? runHC(["rm", bot.herdrSessionName], cwd: nil)
    }

    public func queryStatus(for bot: Bot) async -> BotRuntimeStatus {
        await queryTerminalStatus(name: bot.herdrSessionName)
    }

    public func readTailOutput(for bot: Bot, lines: Int = 80) async -> String? {
        let count = lines > 0 ? lines : Self.defaultTailLines
        return await readTerminalOutput(name: bot.herdrSessionName, lines: count)
    }

    public func attachShellCommand(for bot: Bot) -> String {
        attachShellCommand(forTerminal: bot.herdrSessionName)
    }

    #if !os(iOS)
    /// 订阅 LuluBot 终端的状态变化：每有一行事件就回调一次涉及的终端名（无法识别时为 nil）
    public func followEvents(
        onEvent: @escaping @Sendable (String?) -> Void,
        onTitle: @escaping @Sendable (String, String?) -> Void = { _, _ in },
        onTermination: (@Sendable () -> Void)? = nil
    ) -> Process? {
        guard let hc = resolveHCBinary() else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: hc)
        process.arguments = ["events", "--json", "--label", Self.terminalLabel]
        var env = ProcessInfo.processInfo.environment
        env["HC_SESSION"] = Self.coreSessionName
        process.environment = env
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        let buffer = LineBuffer()
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            for line in buffer.append(data) {
                let object = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] ?? [:]
                let payload = object["params"] as? [String: Any] ?? object
                let terminal = Self.terminalName(inEvent: payload)
                if payload["type"] as? String == "title", let terminal,
                   let data = payload["data"] as? [String: Any] {
                    let title = (data["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    onTitle(terminal, title?.isEmpty == false ? title : nil)
                } else {
                    onEvent(terminal)
                }
            }
        }
        if let onTermination {
            process.terminationHandler = { _ in onTermination() }
        }
        do {
            try process.run()
            return process
        } catch {
            return nil
        }
    }
    #endif

    // MARK: - 解析

    private static func terminalName(inEvent object: [String: Any]) -> String? {
        for key in ["name", "terminal"] {
            if let value = object[key] as? String { return value }
            if let nested = object[key] as? [String: Any], let name = nested["name"] as? String { return name }
        }
        return nil
    }

    static func parseTerminalRecord(_ data: Data) -> BotRuntimeStatus {
        guard let record = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .offline
        }
        return parseTerminalStatus(from: record)
    }

    /// herdr 上报 MCP 表单请求时的提示前缀（如「MCP input: elicit」）
    public static let mcpFormMessagePrefix = "MCP input:"

    private static func parseTerminalStatus(from record: [String: Any]) -> BotRuntimeStatus {
        var status = parseTerminalState(from: record)
        status.address = record["address"] as? String
        status.buildId = (record["labels"] as? [String: Any])?[buildLabelKey] as? String
        return status
    }

    private static func parseTerminalState(from record: [String: Any]) -> BotRuntimeStatus {
        let turn = record["turn"] as? Int
        let rawTitle = (record["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (rawTitle?.isEmpty == false) ? rawTitle : nil
        let statusSince = parseEpochMillis(record["status_ms"])
        let createdAt = parseEpochMillis(record["created_ms"])
        let exitCode = (record["exit_code"] as? NSNumber)?.int32Value
        let exitReason = (record["reason"] as? String).flatMap { $0.isEmpty ? nil : $0 }

        guard record["state"] as? String == "live" else {
            return BotRuntimeStatus(
                state: .offline,
                turn: turn,
                title: title,
                statusSince: statusSince,
                createdAt: createdAt,
                exitCode: exitCode,
                exitReason: exitReason
            )
        }
        let status = record["status"] as? [String: Any]
        let word = (status?["state"] as? String) ?? (record["status"] as? String)
        let message = (status?["msg"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let rawProgress = (status?["progress"] as? NSNumber)?.intValue
        let progress = rawProgress.flatMap { (0...100).contains($0) ? $0 : nil }
        let foreground = record["foreground"] as? [String: Any]
        let foregroundCwd = (foreground?["cwd"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let foregroundCommand = summarizeForegroundCommand(foreground: foreground)

        switch word?.lowercased() {
        case "working":
            return BotRuntimeStatus(
                state: .working,
                message: message,
                turn: turn,
                title: title,
                statusSince: statusSince,
                createdAt: createdAt,
                progress: progress,
                foregroundCommand: foregroundCommand,
                foregroundCwd: foregroundCwd
            )
        case "blocked":
            var kind = (status?["kind"] as? String).flatMap(BotBlockedPrompt.Kind.init(rawValue:)) ?? .unknown
            // MCP 表单（elicitation）字段任意，无法用一行回答填写，按未知处理引导到终端
            if kind == .question, message?.hasPrefix(mcpFormMessagePrefix) == true { kind = .unknown }
            return BotRuntimeStatus(
                state: .blocked,
                blocked: BotBlockedPrompt(kind: kind, message: message),
                message: message,
                turn: turn,
                title: title,
                statusSince: statusSince,
                createdAt: createdAt,
                progress: progress,
                foregroundCommand: foregroundCommand,
                foregroundCwd: foregroundCwd
            )
        case nil:
            // 程序不上报状态（未接入 OSC 7501 的自定义命令）：herdr 只知道它在运行，靠 foregroundCommand 透视当前子命令
            return BotRuntimeStatus(
                state: .running,
                turn: turn,
                title: title,
                statusSince: statusSince,
                createdAt: createdAt,
                foregroundCommand: foregroundCommand,
                foregroundCwd: foregroundCwd
            )
        default:
            return BotRuntimeStatus(
                state: .idle,
                message: message,
                turn: turn,
                title: title,
                statusSince: statusSince,
                createdAt: createdAt,
                foregroundCommand: foregroundCommand,
                foregroundCwd: foregroundCwd,
                errorMessage: word?.lowercased() == "error" ? (message ?? L("Agent 报错", "Agent error")) : nil
            )
        }
    }

    private static func parseEpochMillis(_ value: Any?) -> Date? {
        guard let num = value as? NSNumber else { return nil }
        let ms = num.doubleValue
        guard ms > 0 else { return nil }
        return Date(timeIntervalSince1970: ms / 1000.0)
    }

    /// 提取有意义的前台子命令（过滤 Agent 自身主进程与空闲 Shell），用于展示 `swift test` / `git diff` 等实时活动
    static func summarizeForegroundCommand(foreground: [String: Any]?) -> String? {
        guard let foreground else { return nil }
        let ignoredBinaries: Set<String> = [
            "claude", "codex", "agy", "antigravity", "antigravity-cli", "pi",
            "node", "bun", "deno",
            "sh", "bash", "zsh", "fish", "nu", "env", "login"
        ]
        if let argv = foreground["argv"] as? [String], let first = argv.first, !first.isEmpty {
            let binary = URL(fileURLWithPath: first).lastPathComponent.lowercased()
            if ignoredBinaries.contains(binary) { return nil }
            let cleanArgs = argv.dropFirst()
                .prefix(3)
                .map { arg -> String in
                    if arg.count > 24 && arg.contains("/") {
                        return URL(fileURLWithPath: arg).lastPathComponent
                    }
                    return arg
                }
            let combined = ([URL(fileURLWithPath: first).lastPathComponent] + cleanArgs).joined(separator: " ")
            return combined.count > 56 ? String(combined.prefix(56)) + "…" : combined
        }
        if let name = (foreground["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !name.isEmpty,
           !ignoredBinaries.contains(name.lowercased()) {
            return name
        }
        return nil
    }

    static func parseSubagentRecord(_ data: Data, fallbackParent: String? = nil) -> SubagentTerminalInfo? {
        guard let record = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return parseSubagentObject(record, fallbackParent: fallbackParent)
    }

    static func parseSubagentList(_ data: Data, fallbackParent: String? = nil) -> [SubagentTerminalInfo] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let terminals = root["terminals"] as? [[String: Any]] else {
            return []
        }
        return terminals.compactMap { parseSubagentObject($0, fallbackParent: fallbackParent) }
    }

    private static func parseSubagentObject(_ record: [String: Any], fallbackParent: String?) -> SubagentTerminalInfo? {
        guard let name = (record["name"] as? String) ?? (record["address"] as? String), !name.isEmpty else {
            return nil
        }
        let labels = record["labels"] as? [String: String] ?? [:]
        let agentId = labels[Self.agentLabelKey]
            ?? (record["agent"] as? String)
            ?? "agent"
        let parent = labels[Self.parentLabelKey] ?? fallbackParent
        let foregroundCwd = (record["foreground"] as? [String: Any])?["cwd"] as? String
        let cwd = foregroundCwd ?? (record["cwd"] as? String) ?? ""
        let isLive = (record["state"] as? String) == "live"
        return SubagentTerminalInfo(
            name: name,
            address: record["address"] as? String,
            agentId: agentId,
            parentSessionName: parent,
            cwd: cwd,
            isLive: isLive,
            status: parseTerminalStatus(from: record),
            reason: record["reason"] as? String,
            turn: record["turn"] as? Int
        )
    }

    static func isBlockedError(_ error: Error) -> Bool {
        guard case .commandFailed(_, _, let detail) = error as? RuntimeExecutionError else {
            return false
        }
        return detail.contains("\"kind\":\"blocked\"") || detail.contains("is blocked")
    }

    static func isStillStartingError(_ error: Error) -> Bool {
        guard case .commandFailed(_, _, let detail) = error as? RuntimeExecutionError else {
            return false
        }
        return detail.contains("is still starting")
    }

    /// 投递时终端已结束（herdr error.kind == finished）：Agent 在查状态之后才真正退出（如 codex 优雅退出很慢）
    static func isFinishedError(_ error: Error) -> Bool {
        guard case .commandFailed(_, _, let detail) = error as? RuntimeExecutionError else {
            return false
        }
        if let error = (try? JSONSerialization.jsonObject(with: Data(detail.utf8)) as? [String: Any])?["error"] as? [String: Any],
           error["kind"] as? String == "finished" {
            return true
        }
        return detail.contains("\"kind\":\"finished\"")
    }

    static func isBuildMismatchError(_ error: Error) -> Bool {
        guard case .commandFailed(_, _, let detail) = error as? RuntimeExecutionError else {
            return false
        }
        return detail.contains("is not current for core build")
            || (detail.contains("no holder") && detail.contains("server restart"))
    }

    // MARK: - 内部

    /// 等到 Agent 上报 idle / blocked 或退出；不上报状态的程序等满时限
    private func waitUntilReady(terminalName: String, trustPrompt: StartupTrustPrompt?) async {
        if trustPrompt != nil {
            autoConfirming.withLock { _ = autoConfirmingTerminals.insert(terminalName) }
        }
        defer {
            if trustPrompt != nil {
                autoConfirming.withLock { _ = autoConfirmingTerminals.remove(terminalName) }
                onAutoConfirmEnded?(terminalName)
            }
        }
        let deadline = Date().addingTimeInterval(Self.sessionReadyWaitSeconds)
        var trustAttempts = 0
        var unreportedSince: Date?
        while Date() < deadline {
            let status = await queryTerminalStatus(name: terminalName)
            if status.state != .running { unreportedSince = nil }
            switch status.state {
            case .blocked:
                // 只认 Agent 自己上报的信任提示；提示刚出现时可能还不接受输入，按键被丢弃则稍后重试
                guard let trustPrompt, trustAttempts < Self.trustPromptMaxAttempts,
                      status.blocked?.message?.localizedCaseInsensitiveContains(trustPrompt.message) == true else { return }
                trustAttempts += 1
                try? await Task.sleep(for: .milliseconds(Self.trustPromptSettleMillis))
                _ = try? await runHCWhenSettled(["keys", terminalName] + trustPrompt.keys, cwd: nil)
            case .idle, .offline:
                return
            case .running:
                // 刚启动的程序可能稍后才上报；持续不上报（如 Codex）满时限且已有非空白渲染后再视为就绪，
                // 避免在 zsh -ilc 空屏阶段提前投递
                let since = unreportedSince ?? Date()
                unreportedSince = since
                if Date().timeIntervalSince(since) >= Self.unreportedStartupWaitSeconds,
                   let screen = await readTerminalOutput(name: terminalName, lines: 0),
                   !screen.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return
                }
                try? await Task.sleep(for: .milliseconds(Self.sessionReadyPollMillis))
            case .working:
                try? await Task.sleep(for: .milliseconds(Self.sessionReadyPollMillis))
            }
        }
    }

    @discardableResult
    private func runHC(_ arguments: [String], cwd: String?, allowServerRestartRetry: Bool = true) throws -> String {
        guard let hc = resolveHCBinary() else {
            throw RuntimeExecutionError.binaryNotFound("hc")
        }
        let env = ["HC_SESSION": Self.coreSessionName]
        do {
            return try ProcessRunner.run(
                executable: hc,
                arguments: arguments,
                cwd: cwd,
                timeout: Self.controlCommandTimeout,
                extraEnvironment: env
            )
        } catch {
            guard allowServerRestartRetry, Self.isBuildMismatchError(error) else { throw error }
            _ = try? ProcessRunner.run(
                executable: hc,
                arguments: ["server", "restart"],
                timeout: Self.controlCommandTimeout,
                extraEnvironment: env
            )
            return try ProcessRunner.run(
                executable: hc,
                arguments: arguments,
                cwd: cwd,
                timeout: Self.controlCommandTimeout,
                extraEnvironment: env
            )
        }
    }
}

/// 把流式输出切成完整的行
private final class LineBuffer: @unchecked Sendable {
    private var pending = Data()
    private let lock = NSLock()

    func append(_ data: Data) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        pending.append(data)
        var lines: [String] = []
        while let newline = pending.firstIndex(of: 0x0A) {
            let line = pending[pending.startIndex..<newline]
            pending.removeSubrange(pending.startIndex...newline)
            if let text = String(data: line, encoding: .utf8), !text.isEmpty { lines.append(text) }
        }
        return lines
    }
}
