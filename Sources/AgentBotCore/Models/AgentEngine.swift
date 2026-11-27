import Foundation

/// Agent 的接入方式：决定 AgentBot MCP 注入位置、目录信任方式与配置目录环境变量
public enum AgentIntegration: String, Codable, CaseIterable, Sendable, Identifiable {
    /// 工作区 `.mcp.json`；信任写入 `<配置目录>/.claude.json`
    case claudeCode
    /// MCP 与信任都通过启动参数 `-c` 传入（Codex 不读取工作区内的 MCP 配置）
    case codex
    /// 插件 `<配置目录>/config/plugins/agentbot`；信任通过 `--settings` 传入（不落盘）
    case agy
    /// 不注入 MCP、不处理信任（Bot 无法使用 AgentBot 工具与 memory）
    case generic

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .claudeCode: return "Claude Code 兼容"
        case .codex: return "Codex 兼容"
        case .agy: return "Antigravity 兼容"
        case .generic: return "其他（不注入 MCP）"
        }
    }

    /// 指向非默认配置目录时设置的环境变量
    var configDirEnvName: String? {
        switch self {
        case .claudeCode: return "CLAUDE_CONFIG_DIR"
        case .codex: return "CODEX_HOME"
        case .agy, .generic: return nil
        }
    }

    public var instructionsFileName: String {
        self == .claudeCode ? "CLAUDE.md" : "AGENTS.md"
    }

    public var skillsRelativePath: String {
        self == .claudeCode ? ".claude/skills" : ".agents/skills"
    }
}

/// 外部 Agent：在 herdr-core 终端里常驻的任意 CLI；状态完全来自 herdr（程序自身上报的 OSC 7501）
public struct ExternalAgent: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    /// 首次启动命令（首个元素为入口命令名或绝对路径）；`{bot_id}` 替换为 Bot id
    public var command: [String]
    /// 已有对话时的恢复命令；为空时沿用启动命令
    public var resumeCommand: [String]?
    /// Agent 自己的配置目录（支持 ~）；为空表示使用 Agent 的默认位置
    public var configDir: String?
    public var integration: AgentIntegration
    public var isBuiltin: Bool

    public init(
        id: String,
        name: String,
        command: [String],
        resumeCommand: [String]? = nil,
        configDir: String? = nil,
        integration: AgentIntegration,
        isBuiltin: Bool = false
    ) {
        self.id = id
        self.name = name
        self.command = command
        self.resumeCommand = resumeCommand
        self.configDir = configDir
        self.integration = integration
        self.isBuiltin = isBuiltin
    }

    public var executableName: String { command.first ?? "" }

    public var executablePath: String? {
        ProcessRunner.findExecutable((executableName as NSString).expandingTildeInPath)
    }

    public var isInstalled: Bool { executablePath != nil }

    /// 展开 ~ 后的配置目录；未配置时为该接入方式的默认目录
    public var resolvedConfigDir: String {
        if let configDir, !configDir.trimmingCharacters(in: .whitespaces).isEmpty {
            return (configDir as NSString).expandingTildeInPath
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        switch integration {
        case .claudeCode: return "\(home)/.claude"
        case .codex: return "\(home)/.codex"
        case .agy: return "\(home)/.gemini"
        case .generic: return home
        }
    }

    /// 本机安装的版本号（--version 第一行）
    public func installedVersion() -> String? {
        guard let path = executablePath,
              let output = try? ProcessRunner.run(executable: path, arguments: ["--version"], timeout: 5) else {
            return nil
        }
        return output.split(whereSeparator: \.isNewline).first.map { String($0).trimmingCharacters(in: .whitespaces) }
    }

    /// 为 Bot 生成启动命令：选择启动/恢复模板 → 解析入口命令 → 追加信任与 MCP 参数 → 必要时用 env 指定配置目录
    public func launchCommand(for bot: Bot, helpers: AgentBotHelpers) -> [String] {
        let template = bot.hasConversation ? (resumeCommand ?? command) : command
        var argv = template.map { $0.replacingOccurrences(of: "{bot_id}", with: bot.id) }
        guard !argv.isEmpty else { return [] }
        if let path = executablePath { argv[0] = path }
        argv += trustArguments(workspace: bot.workspacePath)
        if integration == .codex {
            argv += Self.codexMCPArguments(helpers.mcpServers(botId: bot.id))
        }

        if let envName = integration.configDirEnvName, configDir?.isEmpty == false {
            return ["/usr/bin/env", "\(envName)=\(resolvedConfigDir)"] + argv
        }
        return argv
    }

    /// 默认信任 Bot 工作目录（不弹信任确认）
    func trustArguments(workspace: String) -> [String] {
        // macOS 的 /tmp 等路径会被解析成 /private/...，两种写法都传
        let paths = Array(Set([workspace, URL(fileURLWithPath: workspace).resolvingSymlinksInPath().path])).sorted()
        switch integration {
        case .codex:
            return paths.flatMap { ["-c", "projects.\"\($0)\".trust_level=\"trusted\""] }
        case .agy:
            let json = (try? JSONSerialization.data(withJSONObject: ["trustedWorkspaces": paths], options: [.withoutEscapingSlashes]))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            return ["--settings", json]
        case .claudeCode, .generic:
            return []
        }
    }

    static func codexMCPArguments(_ servers: [String: MCPServerSpec]) -> [String] {
        func quoted(_ value: String) -> String {
            "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        return servers.sorted(by: { $0.key < $1.key }).flatMap { name, spec in
            var args = [
                "-c", "mcp_servers.\(name).command=\(quoted(spec.command))",
                "-c", "mcp_servers.\(name).args=[\(spec.args.map(quoted).joined(separator: ","))]"
            ]
            if !spec.env.isEmpty {
                let env = spec.env.sorted(by: { $0.key < $1.key }).map { "\($0.key)=\(quoted($0.value))" }.joined(separator: ",")
                args += ["-c", "mcp_servers.\(name).env={\(env)}"]
            }
            return args
        }
    }

    // MARK: - 内置 Agent（auto 权限模式、默认信任；均可在设置中覆盖）

    public static let claudeCode = ExternalAgent(
        id: "claude-code",
        name: "Claude Code",
        // Bot id 本身是 UUID，直接作为会话 ID，恢复时无需额外记录
        command: ["claude", "--permission-mode", "auto", "--session-id", "{bot_id}"],
        resumeCommand: ["claude", "--permission-mode", "auto", "--resume", "{bot_id}"],
        integration: .claudeCode,
        isBuiltin: true
    )

    public static let codex = ExternalAgent(
        id: "codex",
        name: "Codex",
        // 信任用户已配置的钩子：Codex 不上报状态，钩子审查弹窗会让 Bot 卡住且无法感知
        command: ["codex", "--approve-for-me", "--dangerously-bypass-hook-trust"],
        resumeCommand: ["codex", "resume", "--last", "--approve-for-me", "--dangerously-bypass-hook-trust"],
        integration: .codex,
        isBuiltin: true
    )

    public static let agy = ExternalAgent(
        id: "agy",
        name: "Antigravity",
        command: ["agy", "--mode", "auto"],
        resumeCommand: ["agy", "--mode", "auto", "--continue"],
        integration: .agy,
        isBuiltin: true
    )

    public static let builtins: [ExternalAgent] = [.claudeCode, .codex, .agy]
}

/// App 内置的辅助程序位置
public struct AgentBotHelpers: Sendable, Equatable {
    /// AgentBot MCP 程序
    public var mcpPath: String
    /// 内置 memory（ai-memory）
    public var memoryPath: String?

    public init(mcpPath: String, memoryPath: String?) {
        self.mcpPath = mcpPath
        self.memoryPath = memoryPath
    }

    /// agentbot-mcp 在 .app 中的相对位置
    static let mcpRelativePath = "Contents/MacOS/agentbot-mcp"
    /// ai-memory 在 .app 中的相对位置
    static let memoryRelativePath = "Contents/Helpers/ai-memory"

    /// 从 .app 包定位；开发期直接运行可执行文件时回退到同目录与 PATH
    public static func locate(bundleURL: URL = Bundle.main.bundleURL, fileManager: FileManager = .default) -> AgentBotHelpers {
        if bundleURL.pathExtension == "app" {
            let memory = bundleURL.appendingPathComponent(memoryRelativePath).path
            return AgentBotHelpers(
                mcpPath: bundleURL.appendingPathComponent(mcpRelativePath).path,
                memoryPath: fileManager.isExecutableFile(atPath: memory) ? memory : nil
            )
        }
        let dir = Bundle.main.executableURL?.deletingLastPathComponent() ?? bundleURL
        return AgentBotHelpers(
            mcpPath: dir.appendingPathComponent("agentbot-mcp").path,
            memoryPath: ProcessRunner.findExecutable("ai-memory")
        )
    }

    /// 注入给 Agent 的 MCP 服务：agentbot（协作与回传）+ memory
    public func mcpServers(botId: String?) -> [String: MCPServerSpec] {
        let env = botId.map { ["AGENTBOT_BOT_ID": $0] } ?? [:]
        var servers = ["agentbot": MCPServerSpec(command: mcpPath, args: ["serve"], env: env)]
        if memoryPath != nil {
            servers["memory"] = MCPServerSpec(command: mcpPath, args: ["memory"], env: env)
        }
        return servers
    }
}

/// 一个 stdio MCP 服务的启动描述
public struct MCPServerSpec: Equatable, Sendable {
    public var command: String
    public var args: [String]
    public var env: [String: String]

    var jsonObject: [String: Any] {
        var entry: [String: Any] = ["command": command, "args": args]
        if !env.isEmpty { entry["env"] = env }
        return entry
    }
}
