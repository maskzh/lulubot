import Foundation

/// Agent 的接入方式：决定 LuluBot MCP 注入位置、目录信任方式与配置目录环境变量
public enum AgentIntegration: String, Codable, CaseIterable, Sendable, Identifiable {
    /// 工作区 `.mcp.json`；目录信任由运行时在启动时代为确认（不写用户配置）
    case claudeCode
    /// MCP 与信任都通过启动参数 `-c` 传入（Codex 不读取工作区内的 MCP 配置）
    case codex
    /// 插件 `<工作区>/.agents/plugins/lulubot`；信任通过 `--settings` 传入（不落盘）
    case agy
    /// 工作区 `.pi/mcp.json` 与 `.pi/extensions`；信任通过 `--approve` 只对本次生效（不落盘）
    case pi

    public var id: String { rawValue }

    /// 不认识的接入方式（新版 server 新增的 Agent）按 Codex 兼容解码：旧客户端不能因为一个 Agent 让整个快照解码失败、反复断连
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = AgentIntegration(rawValue: raw) ?? .codex
    }

    public var title: String {
        switch self {
        case .claudeCode: return L("Claude Code 兼容", "Claude Code Compatible")
        case .codex: return L("Codex 兼容", "Codex Compatible")
        case .agy: return L("Antigravity 兼容", "Antigravity Compatible")
        case .pi: return L("Pi 兼容", "Pi Compatible")
        }
    }

    /// 指令文件：各 Agent 统一 AGENTS.md（Claude Code 在没有 CLAUDE.md 时读取 AGENTS.md）
    public var instructionsFileName: String {
        "AGENTS.md"
    }

    public var skillsRelativePath: String {
        self == .claudeCode ? ".claude/skills" : ".agents/skills"
    }

    /// 「立即发送」菜单项的副标题：说明补键对当前任务的影响（claude-code / agy 不打断当前任务）
    public var sendNowHint: String {
        switch self {
        case .claudeCode, .agy:
            return L("插入当前任务，不打断", "Insert into the current task without interrupting")
        case .codex, .pi:
            return L("中断当前步骤后发送", "Interrupt the current step, then send")
        }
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
    public var integration: AgentIntegration
    public var isBuiltin: Bool

    public init(
        id: String,
        name: String,
        command: [String],
        resumeCommand: [String]? = nil,
        integration: AgentIntegration,
        isBuiltin: Bool = false
    ) {
        self.id = id
        self.name = name
        self.command = command
        self.resumeCommand = resumeCommand
        self.integration = integration
        self.isBuiltin = isBuiltin
    }

    public var executableName: String { command.first ?? "" }

    public var executablePath: String? {
        ProcessRunner.findExecutable((executableName as NSString).expandingTildeInPath)
    }

    /// PATH 里有可执行文件，或是登录 shell 里的 alias / 函数
    public var isInstalled: Bool { executablePath != nil || LoginShell.isAvailable(executableName) }

    /// 启动前确认已安装：缓存为不可用时绕过缓存再探测一次，避免一次偶发失败让整个进程都报未安装
    public var isInstalledRechecked: Bool { isInstalled || LoginShell.recheck(executableName) }

    /// 从 `--version` 输出里提取纯版本号（形如 `2.1.332` / `0.172.0`）：取第一个匹配，没有则返回 nil
    public static func versionNumber(from output: String) -> String? {
        output.firstMatch(of: /\d+(?:\.\d+)+/).map { String($0.output) }
    }

    /// 本机安装的版本号（优先提取纯版本号，提取失败时回退 --version 第一行）
    public func installedVersion() -> String? {
        let output: String?
        if let path = executablePath {
            output = try? ProcessRunner.run(executable: path, arguments: ["--version"], timeout: 5)
        } else {
            output = try? LoginShell.run([executableName, "--version"], timeout: LoginShell.probeTimeout)
        }
        guard let output else { return nil }
        guard let firstLine = output.split(whereSeparator: \.isNewline).first.map({ String($0).trimmingCharacters(in: .whitespaces) }) else { return nil }
        return Self.versionNumber(from: output) ?? firstLine
    }

    /// 为 Bot 生成启动命令：选择启动/恢复模板 → 替换 {bot_id} → 追加信任与 MCP 参数 → 用 env 带上会话环境变量。
    /// 配置目录等 Agent 自身的环境由用户 shell 决定（见 LoginShell），这里不干预
    /// - conversationId：钩子记下的 Agent 会话 id；有它时恢复指定会话，而不是「该目录最近一次」（单聊与群会话共用工作目录，按目录恢复会串）
    /// - sharedWorkspacePath：跨 Bot 共享协作目录路径，传入时向对应 Agent 放行该目录访问
    public func launchCommand(
        for bot: Bot,
        helpers: LuluBotHelpers,
        conversationId: String? = nil,
        sharedWorkspacePath: String? = nil
    ) -> [String] {
        var template = bot.hasConversation ? (resumeCommand ?? command) : command
        if bot.hasConversation, let conversationId {
            template = Self.resuming(template, conversationId: conversationId, integration: integration)
        }
        var argv = template.map { $0.replacingOccurrences(of: "{bot_id}", with: bot.effectiveSessionId) }
        guard !argv.isEmpty else { return [] }
        argv += trustArguments(workspace: bot.workspacePath, sharedWorkspacePath: sharedWorkspacePath)
        if integration == .codex {
            argv += Self.codexMCPArguments(helpers.mcpServers(botId: bot.id, sessionKey: bot.herdrSessionName))
        }
        // render blocking 模式会一直等到用户作答，放宽 MCP 工具调用的超时
        let timeoutSeconds = Int(BotCollaboration.renderCardTimeout.components.seconds)
        var extraEnv = Self.nonInteractiveEnvironment + ["\(Bot.sessionKeyEnvName)=\(bot.herdrSessionName)"]
        switch integration {
        case .codex:
            argv += ["-c", "mcp_servers.lulubot.tool_timeout_sec=\(timeoutSeconds)"]
            // 工作区 .codex/hooks.json 里的过程钩子需要打开钩子功能（只对本次会话生效）
            argv += ["-c", "features.codex_hooks=true"]
        case .claudeCode: extraEnv.append("MCP_TOOL_TIMEOUT=\(timeoutSeconds * 1000)")
        // Pi 默认等终端确认支持后才上报 OSC 7501，这里直接打开，不依赖探测
        case .pi: extraEnv.append("PI_PROGRAM_STATUS=1")
        case .agy: break
        }
        return ["/usr/bin/env"] + extraEnv + argv
    }

    /// 把「恢复最近一次」换成「恢复指定会话」：agy 的 `--continue` / `-c` → `--conversation <id>`，codex 的 `--last` → `<id>`；
    /// Claude Code 的 `--resume {bot_id}` → `--resume <id>`（终端里 /clear 后会话 id 会变）；Pi 按 `{bot_id}` 恢复，模板里没有对应参数时原样返回
    static func resuming(_ template: [String], conversationId: String, integration: AgentIntegration) -> [String] {
        let latestFlags: Set<String>
        let replacement: [String]
        switch integration {
        case .claudeCode:
            return template.enumerated().map { index, arg in
                index > 0 && template[index - 1] == "--resume" && arg.contains("{bot_id}") ? conversationId : arg
            }
        case .agy:
            latestFlags = ["--continue", "-c"]
            replacement = ["--conversation", conversationId]
        case .codex:
            latestFlags = ["--last"]
            replacement = [conversationId]
        case .pi:
            return template
        }
        return template.flatMap { latestFlags.contains($0) ? replacement : [$0] }
    }

    /// Bot 终端前无人值守，只对 Bot 会话生效：git 需要凭据时直接失败、不打开编辑器，避免命令卡在等待输入
    static let nonInteractiveEnvironment = ["GIT_TERMINAL_PROMPT=0", "GIT_EDITOR=true"]

    /// 为编码子 Agent 生成启动命令：不污染目标仓库配置（不写 .mcp.json / CLAUDE.md / 插件），去掉主 Bot 会话绑定参数，仅追加目录信任
    public func subagentLaunchCommand(cwd: String) -> [String] {
        let argv = Self.stripSessionBindingArguments(from: command)
        guard !argv.isEmpty else { return [] }
        return argv + subagentTrustArguments(workspace: cwd)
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

    /// 子 Agent 专用目录信任参数（不注入 LuluBot MCP，保持目标代码仓库干净）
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
        case .pi:
            return ["--approve"]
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

    /// 默认信任 Bot 工作目录（不弹信任确认），并预先放行 LuluBot 自己的 MCP 工具（reply 等不弹授权确认）与共享协作目录
    func trustArguments(workspace: String, sharedWorkspacePath: String? = nil) -> [String] {
        let paths = Self.trustPaths(for: workspace)
        let sharedPaths = sharedWorkspacePath.flatMap { $0.isEmpty ? nil : Self.trustPaths(for: $0) } ?? []
        switch integration {
        case .codex:
            var args = paths.flatMap { ["-c", "projects.\"\($0)\".trust_level=\"trusted\""] }
            if !sharedPaths.isEmpty {
                let roots = sharedPaths.map(Self.tomlQuoted).joined(separator: ",")
                args += ["-c", "sandbox_workspace_write.writable_roots=[\(roots)]"]
            }
            return args
        case .agy:
            // agy 插件中的服务名为「插件名_服务名」；--settings 只对本次会话生效
            let allow = LuluBotHelpers.mcpServerNames.map { "mcp(\(LuluBotHelpers.agyPluginName)_\($0)/*)" }
            let trustedWorkspaces = Array(Set(paths + sharedPaths)).sorted()
            let settings: [String: Any] = ["trustedWorkspaces": trustedWorkspaces, "permissions": ["allow": allow]]
            let json = (try? JSONSerialization.data(withJSONObject: settings, options: [.withoutEscapingSlashes, .sortedKeys]))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            return ["--settings", json]
        case .claudeCode:
            // 交互提问统一走 lulubot 的 render（在 LuluBot 界面作答）；计划审批在卡片上看不到计划内容，一并禁用
            var args = ["--allowedTools"] + LuluBotHelpers.mcpServerNames.map { "mcp__\($0)" }
                + ["--disallowedTools", "AskUserQuestion", "EnterPlanMode", "ExitPlanMode"]
            if !sharedPaths.isEmpty {
                // 改用 --settings 注入共享目录权限，避免 --add-dir 启动时弹目录确认弹窗；Claude Code 以 // 表示绝对路径规则
                let allow = sharedPaths.flatMap { path -> [String] in
                    var normalized = path
                    while normalized.count > 1 && normalized.hasSuffix("/") { normalized.removeLast() }
                    let pattern = normalized == "/" ? "//**" : "/\(normalized)/**"
                    return Self.claudeSharedDirectoryTools.map { "\($0)(\(pattern))" }
                }
                let settings: [String: Any] = [
                    "permissions": [
                        "additionalDirectories": sharedPaths,
                        "allow": allow,
                    ],
                ]
                let json = (try? JSONSerialization.data(withJSONObject: settings, options: [.withoutEscapingSlashes, .sortedKeys]))
                    .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
                args += ["--settings", json]
            }
            return args
        case .pi:
            // 只对本次信任工作目录：加载工作区 .pi/mcp.json 与过程扩展，不写 Pi 的信任记录
            return ["--approve"]
        }
    }

    /// Claude Code 对共享协作目录预先放行的文件读写工具
    private static let claudeSharedDirectoryTools = ["Read", "Edit", "Write"]

    private static func tomlQuoted(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    static func codexMCPArguments(_ servers: [String: MCPServerSpec]) -> [String] {
        func inlineTable(_ values: [String: String]) -> String {
            "{" + values.sorted(by: { $0.key < $1.key }).map { "\(tomlQuoted($0.key))=\(tomlQuoted($0.value))" }.joined(separator: ",") + "}"
        }
        return servers.sorted(by: { $0.key < $1.key }).flatMap { name, spec in
            if let url = spec.url {
                var args = ["-c", "mcp_servers.\(name).url=\(tomlQuoted(url))"]
                if !spec.headers.isEmpty { args += ["-c", "mcp_servers.\(name).http_headers=\(inlineTable(spec.headers))"] }
                return args
            }
            var args = [
                "-c", "mcp_servers.\(name).command=\(tomlQuoted(spec.command))",
                "-c", "mcp_servers.\(name).args=[\(spec.args.map(tomlQuoted).joined(separator: ","))]"
            ]
            if !spec.env.isEmpty {
                let env = spec.env.sorted(by: { $0.key < $1.key }).map { "\($0.key)=\(tomlQuoted($0.value))" }.joined(separator: ",")
                args += ["-c", "mcp_servers.\(name).env={\(env)}"]
            }
            return args
        }
    }

    /// 启动时的目录信任确认：Agent 通过 OSC 7501 上报的提示文本与代为确认的按键。
    /// Claude Code 的信任只能记在它自己的配置里，由它在用户确认后自行写入，LuluBot 不改用户配置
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
        // 信任用户已配置的钩子：Codex 不上报状态，钩子审查弹窗会让 Bot 卡住且无法感知。
        // 不加 --approve-for-me：用户 alias 常已带上，重复会让 codex 报错退出；自动批准交给用户自己的 codex 配置
        command: ["codex", "--dangerously-bypass-hook-trust"],
        resumeCommand: ["codex", "resume", "--last", "--dangerously-bypass-hook-trust"],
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

    public static let pi = ExternalAgent(
        id: "pi",
        name: "Pi",
        // --session-id：该目录下有这个 ID 的会话就恢复，没有就新建，启动与恢复共用
        command: ["pi", "--session-id", "{bot_id}"],
        integration: .pi,
        isBuiltin: true
    )

    public static let builtins: [ExternalAgent] = [.claudeCode, .codex, .agy, .pi]
}

/// App 内置的辅助程序位置
public struct LuluBotHelpers: Sendable, Equatable {
    /// LuluBot MCP 程序
    public var mcpPath: String
    /// 内置 memory（ai-memory）
    public var memoryPath: String?
    /// server 的本机 MCP 入口；有它时 lulubot 工具走 HTTP，没有（端口被占等）时退回每个会话一个 stdio 进程
    public var mcpHTTP: MCPHTTPAccess?

    public init(mcpPath: String, memoryPath: String?, mcpHTTP: MCPHTTPAccess? = nil) {
        self.mcpPath = mcpPath
        self.memoryPath = memoryPath
        self.mcpHTTP = mcpHTTP
    }

    /// 当前单二进制 `lulubot` 的构建标识（文件大小 + 修改时间）：App 升级后变化，用于识别仍在跑旧版本的会话
    public var buildId: String? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: mcpPath),
              let size = attributes[.size] as? Int,
              let modified = attributes[.modificationDate] as? Date else { return nil }
        return "\(size)-\(Int(modified.timeIntervalSince1970))"
    }

    /// 单二进制 `lulubot` 在 .app 中的相对位置
    static let mcpRelativePath = "Contents/Helpers/lulubot"
    /// ai-memory 在 .app 中的相对位置
    static let memoryRelativePath = "Contents/Helpers/ai-memory"

    /// 从 .app 包定位；开发期直接运行可执行文件时回退到同目录与 PATH
    public static func locate(bundleURL: URL = Bundle.main.bundleURL, fileManager: FileManager = .default) -> LuluBotHelpers {
        if bundleURL.pathExtension == "app" {
            let memory = bundleURL.appendingPathComponent(memoryRelativePath).path
            return LuluBotHelpers(
                mcpPath: bundleURL.appendingPathComponent(mcpRelativePath).path,
                memoryPath: fileManager.isExecutableFile(atPath: memory) ? memory : nil
            )
        }
        let dir = Bundle.main.executableURL?.deletingLastPathComponent() ?? bundleURL
        return LuluBotHelpers(
            mcpPath: dir.appendingPathComponent("lulubot").path,
            memoryPath: ProcessRunner.findExecutable("ai-memory")
        )
    }

    /// LuluBot 注入的 MCP 服务名（记忆工具已并入 lulubot）
    static let mcpServerNames = ["lulubot"]
    /// 以前注入过、现已不用的服务名：重新准备工作区时从配置里清掉
    static let retiredMCPServerNames: Set<String> = ["memory"]
    /// agy 插件目录名（agy 只读取全局或插件 MCP）
    static let agyPluginName = "lulubot"

    /// Claude Code 配置里的会话标识：启动时按环境变量展开（手动在工作区启动时没有该变量，展开为空即主会话）
    static let claudeSessionHeaderValue = "${\(Bot.sessionKeyEnvName):-}"
    /// Pi 配置里的会话标识：启动时按环境变量展开
    static let piSessionHeaderValue = "${\(Bot.sessionKeyEnvName)}"

    /// 注入给 Agent 的 MCP 服务：lulubot（协作、回传与记忆）
    /// - sessionKey：HTTP 接入时随请求带上的会话标识，nil 时不带
    public func mcpServers(
        botId: String?,
        sessionKey: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: MCPServerSpec] {
        var servers = stdioMCPServers(botId: botId, environment: environment)
        if let mcpHTTP, let botId {
            var headers = ["Authorization": mcpHTTP.authorization]
            headers[MCPHTTPAccess.sessionHeaderName] = sessionKey
            servers["lulubot"] = MCPServerSpec(url: mcpHTTP.url(botId: botId), headers: headers)
        }
        return servers
    }

    /// 以 stdio 进程注入的 lulubot：进程继承 Agent 的环境变量，自己带上会话标识（配置里不能引用环境变量的 Agent 用它）
    public func stdioMCPServers(
        botId: String?,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: MCPServerSpec] {
        var env = botId.map { ["LULUBOT_BOT_ID": $0] } ?? [:]
        // 自定义数据目录时一并传给 MCP，否则它会去默认目录找 Bot
        if let home = environment[BotStore.homeEnvName], !home.isEmpty { env[BotStore.homeEnvName] = home }
        return ["lulubot": MCPServerSpec(command: mcpPath, args: ["mcp", "serve"], env: env)]
    }
}

/// Agent 启动时上报的目录信任提示，以及代为确认的按键
public struct StartupTrustPrompt: Sendable, Equatable {
    public var message: String
    public var keys: [String]
}

/// 一个 MCP 服务的接入描述：stdio（启动命令）或 HTTP（地址与请求头）
public struct MCPServerSpec: Equatable, Sendable {
    public var command: String
    public var args: [String]
    public var env: [String: String]
    /// Streamable HTTP 地址；有它时按 HTTP 接入，忽略启动命令
    public var url: String?
    public var headers: [String: String]

    public init(command: String, args: [String], env: [String: String]) {
        self.command = command
        self.args = args
        self.env = env
        self.url = nil
        self.headers = [:]
    }

    public init(url: String, headers: [String: String]) {
        self.command = ""
        self.args = []
        self.env = [:]
        self.url = url
        self.headers = headers
    }

    /// Claude Code `.mcp.json` 与 Pi `.pi/mcp.json` 的条目
    var jsonObject: [String: Any] {
        if let url {
            var entry: [String: Any] = ["type": "http", "url": url]
            if !headers.isEmpty { entry["headers"] = headers }
            return entry
        }
        var entry: [String: Any] = ["command": command, "args": args]
        if !env.isEmpty { entry["env"] = env }
        return entry
    }

    /// agy `mcp_config.json` 的条目（HTTP 地址字段叫 serverUrl）
    var agyJSONObject: [String: Any] {
        guard let url else { return jsonObject }
        var entry: [String: Any] = ["serverUrl": url]
        if !headers.isEmpty { entry["headers"] = headers }
        return entry
    }
}
