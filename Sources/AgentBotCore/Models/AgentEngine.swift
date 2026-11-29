import Foundation

/// Agent 的接入方式：决定 AgentBot MCP 注入位置、目录信任方式与配置目录环境变量
public enum AgentIntegration: String, Codable, CaseIterable, Sendable, Identifiable {
    /// 工作区 `.mcp.json`；信任写入 `<配置目录>/.claude.json`
    case claudeCode
    /// MCP 与信任都通过启动参数 `-c` 传入（Codex 不读取工作区内的 MCP 配置）
    case codex
    /// 插件 `<配置目录>/config/plugins/agentbot`；信任通过 `--settings` 传入（不落盘）
    case agy

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .claudeCode: return L("Claude Code 兼容", "Claude Code Compatible")
        case .codex: return L("Codex 兼容", "Codex Compatible")
        case .agy: return L("Antigravity 兼容", "Antigravity Compatible")
        }
    }

    /// 指向非默认配置目录时设置的环境变量
    var configDirEnvName: String? {
        switch self {
        case .claudeCode: return "CLAUDE_CONFIG_DIR"
        case .codex: return "CODEX_HOME"
        case .agy: return nil
        }
    }

    /// 指令文件：各 Agent 统一 AGENTS.md（Claude Code 在没有 CLAUDE.md 时读取 AGENTS.md）
    public var instructionsFileName: String {
        "AGENTS.md"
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

    /// 实际生效的配置目录：设置中指定 > App 环境变量（如 CLAUDE_CONFIG_DIR）> nil（Agent 默认位置）
    public func effectiveConfigDir(environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        if let configDir, !configDir.trimmingCharacters(in: .whitespaces).isEmpty {
            return (configDir as NSString).expandingTildeInPath
        }
        if let name = integration.configDirEnvName, let value = environment[name], !value.isEmpty {
            return (value as NSString).expandingTildeInPath
        }
        return nil
    }

    /// 展开 ~ 后的配置目录；未配置时为该接入方式的默认目录
    public var resolvedConfigDir: String {
        if let dir = effectiveConfigDir() { return dir }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        switch integration {
        case .claudeCode: return "\(home)/.claude"
        case .codex: return "\(home)/.codex"
        case .agy: return "\(home)/.gemini"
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
    public func launchCommand(
        for bot: Bot,
        helpers: AgentBotHelpers,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String] {
        let template = bot.hasConversation ? (resumeCommand ?? command) : command
        var argv = template.map { $0.replacingOccurrences(of: "{bot_id}", with: bot.effectiveSessionId) }
        guard !argv.isEmpty else { return [] }
        if let path = executablePath { argv[0] = path }
        argv += trustArguments(workspace: bot.workspacePath)
        if integration == .codex {
            argv += Self.codexMCPArguments(helpers.mcpServers(botId: bot.id))
        }
        // ask_user 会一直等到用户作答，放宽 MCP 工具调用的超时
        let timeoutSeconds = Int(BotCollaboration.askUserTimeout.components.seconds)
        var extraEnv = Self.nonInteractiveEnvironment
        switch integration {
        case .codex:
            argv += ["-c", "mcp_servers.agentbot.tool_timeout_sec=\(timeoutSeconds)"]
            // 工作区 .codex/hooks.json 里的过程钩子需要打开钩子功能（只对本次会话生效）
            argv += ["-c", "features.codex_hooks=true"]
        case .claudeCode: extraEnv.append("MCP_TOOL_TIMEOUT=\(timeoutSeconds * 1000)")
        case .agy: break
        }

        // 显式指定配置目录：herdr 终端会继承启动守护进程者的环境，不指定时 Agent 读到的目录可能与 AgentBot 写入的不同
        guard let envName = integration.configDirEnvName else { return ["/usr/bin/env"] + extraEnv + argv }
        if let dir = effectiveConfigDir(environment: environment) {
            return ["/usr/bin/env", "\(envName)=\(dir)"] + extraEnv + argv
        }
        return ["/usr/bin/env", "-u", envName] + extraEnv + argv
    }

    /// Bot 终端前无人值守，只对 Bot 会话生效：git 需要凭据时直接失败、不打开编辑器，避免命令卡在等待输入
    static let nonInteractiveEnvironment = ["GIT_TERMINAL_PROMPT=0", "GIT_EDITOR=true"]

    /// 为编码子 Agent 生成启动命令：不污染目标仓库配置（不写 .mcp.json / CLAUDE.md / 插件），去掉主 Bot 会话绑定参数，仅追加目录信任与配置目录环境变量
    public func subagentLaunchCommand(
        cwd: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String] {
        var argv = Self.stripSessionBindingArguments(from: command)
        guard !argv.isEmpty else { return [] }
        if let path = executablePath { argv[0] = path }
        argv += subagentTrustArguments(workspace: cwd)

        guard let envName = integration.configDirEnvName else { return argv }
        if let dir = effectiveConfigDir(environment: environment) {
            return ["/usr/bin/env", "\(envName)=\(dir)"] + argv
        }
        return ["/usr/bin/env", "-u", envName] + argv
    }

    /// 去除命令模板中绑定主 Bot 会话的 `--session-id {bot_id}` / `--resume {bot_id}` 参数，避免子 Agent 与主 Bot 抢占同一会话
    static func stripSessionBindingArguments(from command: [String]) -> [String] {
        var result: [String] = []
        var index = 0
        while index < command.count {
            let arg = command[index]
            if (arg == "--session-id" || arg == "--resume"),
               index + 1 < command.count,
               command[index + 1].contains("{bot_id}") {
                index += 2
                continue
            }
            if arg.contains("{bot_id}") {
                index += 1
                continue
            }
            result.append(arg)
            index += 1
        }
        return result
    }

    /// 子 Agent 专用目录信任参数（不注入 AgentBot MCP，保持目标代码仓库干净）
    func subagentTrustArguments(workspace: String) -> [String] {
        let paths = Self.trustPaths(for: workspace)
        switch integration {
        case .codex:
            return paths.flatMap { ["-c", "projects.\"\($0)\".trust_level=\"trusted\""] }
        case .agy:
            let settings: [String: Any] = ["trustedWorkspaces": paths]
            let json = (try? JSONSerialization.data(withJSONObject: settings, options: [.withoutEscapingSlashes, .sortedKeys]))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            return ["--settings", json]
        case .claudeCode:
            return []
        }
    }

    /// 需要信任的路径：原路径与真实路径（/tmp、/var 等位于 /private 下，Agent 按真实路径判断信任）。
    /// 不用 URL.resolvingSymlinksInPath：它会去掉 /private 前缀
    static func trustPaths(for workspace: String) -> [String] {
        var paths = [workspace]
        if let resolved = realpath(workspace, nil) {
            paths.append(String(cString: resolved))
            free(resolved)
        }
        return Array(Set(paths)).sorted()
    }

    /// 默认信任 Bot 工作目录（不弹信任确认），并预先放行 AgentBot 自己的 MCP 工具（reply 等不弹授权确认）
    func trustArguments(workspace: String) -> [String] {
        let paths = Self.trustPaths(for: workspace)
        switch integration {
        case .codex:
            return paths.flatMap { ["-c", "projects.\"\($0)\".trust_level=\"trusted\""] }
        case .agy:
            // agy 插件中的服务名为「插件名_服务名」；--settings 只对本次会话生效
            let allow = AgentBotHelpers.mcpServerNames.map { "mcp(\(AgentBotHelpers.agyPluginName)_\($0)/*)" }
            let settings: [String: Any] = ["trustedWorkspaces": paths, "permissions": ["allow": allow]]
            let json = (try? JSONSerialization.data(withJSONObject: settings, options: [.withoutEscapingSlashes, .sortedKeys]))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            return ["--settings", json]
        case .claudeCode:
            // 提问统一走 agentbot 的 ask_user（在 AgentBot 界面作答）；计划审批在卡片上看不到计划内容，一并禁用
            return ["--allowedTools"] + AgentBotHelpers.mcpServerNames.map { "mcp__\($0)" }
                + ["--disallowedTools", "AskUserQuestion", "EnterPlanMode", "ExitPlanMode"]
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

    /// 启动时的目录信任确认：Agent 通过 OSC 7501 上报的提示文本与代为确认的按键。
    /// Claude Code 的信任只能记在它自己的配置里，由它在用户确认后自行写入，AgentBot 不改用户配置
    public var startupTrustPrompt: StartupTrustPrompt? {
        // 选项顺序为「No, exit」「Yes, I trust this folder」
        integration == .claudeCode ? StartupTrustPrompt(message: "trust this folder", keys: ["down", "enter"]) : nil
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

    /// 当前 agentbot-mcp 的构建标识（文件大小 + 修改时间）：App 升级后变化，用于识别仍在跑旧版本的会话
    public var buildId: String? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: mcpPath),
              let size = attributes[.size] as? Int,
              let modified = attributes[.modificationDate] as? Date else { return nil }
        return "\(size)-\(Int(modified.timeIntervalSince1970))"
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

    /// AgentBot 注入的 MCP 服务名
    static let mcpServerNames = ["agentbot", "memory"]
    /// agy 插件目录名（agy 只读取全局或插件 MCP）
    static let agyPluginName = "agentbot"

    /// 注入给 Agent 的 MCP 服务：agentbot（协作与回传）+ memory
    public func mcpServers(botId: String?, environment: [String: String] = ProcessInfo.processInfo.environment) -> [String: MCPServerSpec] {
        var env = botId.map { ["AGENTBOT_BOT_ID": $0] } ?? [:]
        // 自定义数据目录时一并传给 MCP，否则它会去默认目录找 Bot
        if let home = environment[BotStore.homeEnvName], !home.isEmpty { env[BotStore.homeEnvName] = home }
        var servers = ["agentbot": MCPServerSpec(command: mcpPath, args: ["serve"], env: env)]
        if memoryPath != nil {
            servers["memory"] = MCPServerSpec(command: mcpPath, args: ["memory"], env: env)
        }
        return servers
    }
}

/// Agent 启动时上报的目录信任提示，以及代为确认的按键
public struct StartupTrustPrompt: Sendable, Equatable {
    public var message: String
    public var keys: [String]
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
