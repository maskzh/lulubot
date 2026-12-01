import Foundation

/// Bot 编排编码子 Agent 的统一协调器（通过 herdr-core 在任意代码仓库中启动、等待、追问、读取、打断与清理子 Agent）
public struct SubagentCoordinator: Sendable {
    public let store: BotStore
    public let runtime: HerdrCoreRuntime
    public let caller: Bot

    public init(store: BotStore, runtime: HerdrCoreRuntime, caller: Bot) {
        self.store = store
        self.runtime = runtime
        self.caller = caller
    }

    public enum Failure: LocalizedError {
        case invalidDirectory(String)
        case unknownAgent(String, available: [String])
        case agentNotInstalled(String)
        case subagentNotFound(String)
        case subagentNotRunning(String)
        case invalidInput(String)

        public var errorDescription: String? {
            switch self {
            case .invalidDirectory(let path):
                return "工作目录不存在或不是文件夹：\(path)"
            case .unknownAgent(let id, let available):
                let hint = available.isEmpty ? "当前未检测到可用 Agent" : "可选：\(available.joined(separator: ", "))"
                return "未找到外部 Agent「\(id)」；\(hint)"
            case .agentNotInstalled(let name):
                return "本机未安装 \(name)"
            case .subagentNotFound(let id):
                return "未找到由当前 Bot 启动的子 Agent「\(id)」，请先用 subagent_list 查看"
            case .subagentNotRunning(let id):
                return "子 Agent「\(id)」已结束运行，无法继续发送消息"
            case .invalidInput(let msg):
                return msg
            }
        }
    }

    // MARK: - 启动

    /// 在目标目录启动一个编码子 Agent（claude-code / codex / agy / 自定义 Agent），就绪后投递初始任务
    public func start(
        agentId: String?,
        cwd: String,
        task: String,
        name: String? = nil,
        randomSuffix: String? = nil
    ) async throws -> String {
        let trimmedTask = task.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTask.isEmpty else { throw Failure.invalidInput("task 不能为空") }

        let resolvedCwd = try resolveWorkingDirectory(cwd)
        let agent = try resolveAgent(requestedId: agentId)
        guard agent.isInstalledRechecked else { throw Failure.agentNotInstalled(agent.name) }

        let terminalName = HerdrCoreRuntime.makeSubagentTerminalName(label: name, randomSuffix: randomSuffix)
        let launchCommand = LoginShell.wrap(agent.subagentLaunchCommand(cwd: resolvedCwd))
        try await runtime.startSubagent(
            name: terminalName,
            cwd: resolvedCwd,
            parentSessionName: caller.herdrSessionName,
            agentId: agent.id,
            command: launchCommand,
            trustPrompt: agent.startupTrustPrompt
        )
        try await runtime.dispatchInitialTask(name: terminalName, message: trimmedTask, cwd: resolvedCwd)
        BotStore.postChanged()

        return """
        已启动编码子 Agent：
        - id: \(terminalName)
        - agent: \(agent.name) (\(agent.id))
        - cwd: \(resolvedCwd)
        - status: 运行中（已投递初始任务）

        接下来可用 `subagent_wait` 等待完成或阻塞并获取输出，`subagent_send` 追问或纠偏，完成后调用 `subagent_stop` 清理。
        """
    }

    // MARK: - 列表

    public func list(includeFinished: Bool = true) async -> String {
        let items = await runtime.listSubagents(
            parentSessionName: caller.herdrSessionName,
            includeFinished: includeFinished
        )
        let installedAgents = store.loadAgents().filter(\.isInstalled).map { "\($0.id)（\($0.name)）" }
        let agentsLine = installedAgents.isEmpty ? "本机未检测到外部 Agent" : "可用 Agent：\(installedAgents.joined(separator: "、"))"

        guard !items.isEmpty else {
            return "当前没有由「\(caller.name)」启动的子 Agent。\n\(agentsLine)"
        }
        let lines = items.map { formatSummaryLine($0) }
        return lines.joined(separator: "\n") + "\n\n" + agentsLine
    }

    // MARK: - 等待（阻塞直至完成 / 阻塞 / 退出 / 超时，自动附带尾部输出）

    public func wait(
        id: String?,
        mode: String = "any",
        timeoutSeconds: Int = 180,
        tailLines: Int = 60
    ) async throws -> String {
        let clampedTimeout = min(max(timeoutSeconds, 5), 600)
        let clampedTail = min(max(tailLines, 0), 200)

        if let id = id?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty {
            _ = try await verifyOwnership(id: id)
            let rawWait = try await runtime.waitTerminal(name: id, timeoutSeconds: clampedTimeout)
            let waitReason = Self.extractWaitReason(from: rawWait)
            let info = await runtime.getSubagentInfo(name: id)
            var parts: [String] = []
            if let info {
                parts.append(formatSummaryLine(info))
            } else {
                parts.append("- \(id)")
            }
            if let waitReason {
                parts.append("等待返回原因：\(waitReason)")
            }
            if let blocked = info?.status.blocked {
                parts.append("阻塞提示（\(blocked.kind.rawValue)）：\(blocked.message ?? "等待输入或授权")")
            }
            if clampedTail > 0, let output = await runtime.readTerminalOutput(name: id, lines: clampedTail) {
                let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    parts.append("最近输出（末尾 \(clampedTail) 行）：\n```\n\(trimmed)\n```")
                }
            }
            return parts.joined(separator: "\n\n")
        }

        // 未指定 id：等待当前 Bot 下的子 Agent（any 或 all）
        let owned = await runtime.listSubagents(parentSessionName: caller.herdrSessionName, includeFinished: false)
        guard !owned.isEmpty else {
            return "当前没有运行中的子 Agent。"
        }
        let resolvedMode = mode == "all" ? "all" : "any"
        let rawWait = try await runtime.waitChildren(
            parentSessionName: caller.herdrSessionName,
            mode: resolvedMode,
            timeoutSeconds: clampedTimeout
        )
        let waitReason = Self.extractWaitReason(from: rawWait)
        let updated = await runtime.listSubagents(parentSessionName: caller.herdrSessionName, includeFinished: true)

        var sections: [String] = []
        if let waitReason {
            sections.append("等待模式：\(resolvedMode) · 返回原因：\(waitReason)")
        }
        sections.append(updated.map { formatSummaryLine($0) }.joined(separator: "\n"))

        // 为已进入 idle / blocked / finished 的子 Agent 附带精简尾部输出，减少一次额外 read 往返
        if clampedTail > 0 {
            let noteworthy = updated.filter { !$0.isLive || $0.status.state != .working }
            for item in noteworthy.prefix(3) {
                if let output = await runtime.readTerminalOutput(name: item.name, lines: min(clampedTail, 40)) {
                    let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        sections.append("[\(item.name)] 最近输出：\n```\n\(trimmed)\n```")
                    }
                }
            }
        }
        return sections.joined(separator: "\n\n")
    }

    // MARK: - 读取 / 追问 / 打断 / 清理

    public func read(id: String, lines: Int = 120) async throws -> String {
        let trimmedId = id.trimmingCharacters(in: .whitespacesAndNewlines)
        let owned = try await verifyOwnership(id: trimmedId)
        let info = await runtime.getSubagentInfo(name: trimmedId) ?? owned
        let clampedLines = min(max(lines, 0), 500)
        let output = await runtime.readTerminalOutput(name: trimmedId, lines: clampedLines)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var result = formatSummaryLine(info)
        if output.isEmpty {
            result += "\n\n（暂无终端输出）"
        } else {
            result += "\n\n```\n\(output)\n```"
        }
        return result
    }

    public func send(id: String, message: String, force: Bool = false) async throws -> String {
        let trimmedId = id.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedMsg = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedMsg.isEmpty else { throw Failure.invalidInput("message 不能为空") }

        let owned = try await verifyOwnership(id: trimmedId)
        guard owned.isLive else { throw Failure.subagentNotRunning(trimmedId) }

        try await runtime.dispatchToTerminal(name: trimmedId, message: trimmedMsg, cwd: owned.cwd, force: force)
        return "已发送给子 Agent「\(trimmedId)」。可用 `subagent_wait` 等待它完成本轮。"
    }

    public func interrupt(id: String) async throws -> String {
        let trimmedId = id.trimmingCharacters(in: .whitespacesAndNewlines)
        let owned = try await verifyOwnership(id: trimmedId)
        guard owned.isLive else { throw Failure.subagentNotRunning(trimmedId) }
        try runtime.interruptTerminal(name: trimmedId)
        return "已向子 Agent「\(trimmedId)」发送停止中断信号（会话保留，可继续发送新指令或停止清理）。"
    }

    public func stop(id: String) async throws -> String {
        let trimmedId = id.trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try await verifyOwnership(id: trimmedId)
        runtime.stopTerminal(name: trimmedId)
        BotStore.postChanged()
        return "已停止并清理子 Agent「\(trimmedId)」。"
    }

    // MARK: - 内部校验与格式化

    private func verifyOwnership(id: String) async throws -> SubagentTerminalInfo {
        let owned = await runtime.listSubagents(parentSessionName: caller.herdrSessionName, includeFinished: true)
        guard let match = owned.first(where: { $0.name == id }) else {
            throw Failure.subagentNotFound(id)
        }
        return match
    }

    private func resolveWorkingDirectory(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw Failure.invalidDirectory(raw) }
        let expanded = (trimmed as NSString).expandingTildeInPath
        let normalized = URL(fileURLWithPath: expanded).standardizedFileURL.path
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: normalized, isDirectory: &isDir), isDir.boolValue else {
            throw Failure.invalidDirectory(normalized)
        }
        return normalized
    }

    private func resolveAgent(requestedId: String?) throws -> ExternalAgent {
        let agents = store.loadAgents()
        let key = requestedId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetId = (key?.isEmpty == false) ? key! : caller.agentId
        if let matched = agents.first(where: {
            $0.id.caseInsensitiveCompare(targetId) == .orderedSame
                || $0.name.caseInsensitiveCompare(targetId) == .orderedSame
        }) {
            return matched
        }
        throw Failure.unknownAgent(targetId, available: agents.filter(\.isInstalled).map(\.id))
    }

    func formatSummaryLine(_ info: SubagentTerminalInfo) -> String {
        let stateLabel: String
        if !info.isLive {
            var details: [String] = []
            if let reason = info.reason ?? info.status.exitReason { details.append(reason) }
            if let code = info.status.exitCode { details.append("code=\(code)") }
            stateLabel = details.isEmpty ? "已退出" : "已退出(\(details.joined(separator: ", ")))"
        } else {
            switch info.status.state {
            case .working:
                if let msg = info.status.message {
                    stateLabel = "处理中：\(msg)"
                } else if let cmd = info.status.foregroundCommand {
                    stateLabel = "处理中：正在执行 \(cmd)"
                } else {
                    stateLabel = "处理中"
                }
            case .blocked:
                stateLabel = info.status.blocked?.message.map { "等待处理：\($0)" } ?? "等待处理"
            case .idle:
                // Agent 报错（如额度用尽、接口异常）时 herdr 上报 error，不能当作正常完成
                if let error = info.status.errorMessage {
                    stateLabel = "出错：\(error)"
                } else {
                    stateLabel = info.hasCompletedAnyTurn ? "空闲（已完成本轮）" : "启动中…"
                }
            case .running:
                if let cmd = info.status.foregroundCommand {
                    stateLabel = "运行中（\(cmd)）"
                } else {
                    stateLabel = "运行中"
                }
            case .offline:
                stateLabel = "已退出"
            }
        }
        return "- \(info.name)（\(info.agentId) · \(stateLabel)）cwd: \(info.cwd)"
    }

    private static func extractWaitReason(from jsonText: String) -> String? {
        guard let data = jsonText.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return object["reason"] as? String
    }
}
