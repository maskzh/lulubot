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

    /// 该 Agent 支持的思考/推理等级（effort）列表（与各自 CLI 参数允许值严格对齐；AGY 模型 ID 已内置等级变体，不单独暴露）
    public var supportedEfforts: [AgentEffort] {
        switch self {
        case .claudeCode:
            return [.low, .medium, .high, .xhigh, .max]
        case .codex:
            return [.none, .minimal, .low, .medium, .high, .xhigh, .max]
        case .agy:
            return []
        case .pi:
            return [.off, .minimal, .low, .medium, .high, .xhigh, .max]
        }
    }

    /// 打开资料页时需要向服务端主动查询配额的 Agent
    public var supportsUsageRefresh: Bool {
        self == .codex || self == .agy
    }

    /// 是否在客户端展示独立的「思考等级」选择器
    public var supportsEffort: Bool {
        !supportedEfforts.isEmpty
    }
}

/// 外部 Agent 可选模型条目（由服务端动态探测并同步到 Mac / iOS 客户端）
public struct AgentModelOption: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var id: String
    public var label: String?

    public init(id: String, label: String? = nil) {
        self.id = id
        self.label = label
    }

    /// 展示名：优先使用服务端解析出的可读名，缺省回退模型 ID
    public var displayTitle: String {
        let trimmed = label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? id : trimmed
    }
}

/// 外部 Agent 思考/推理等级（effort）枚举（值直接对应 CLI 参数）
public enum AgentEffort: String, Codable, Equatable, Hashable, Sendable, CaseIterable, Identifiable {
    case off
    case none
    case minimal
    case low
    case medium
    case high
    case xhigh
    case max

    public var id: String { rawValue }

    /// 本地化展示文案
    public var displayTitle: String {
        switch self {
        case .off, .none: return L("关闭", "Off")
        case .minimal: return L("极低", "Minimal")
        case .low: return L("低", "Low")
        case .medium: return L("中", "Medium")
        case .high: return L("高", "High")
        case .xhigh: return L("极高", "XHigh")
        case .max: return L("最高", "Max")
        }
    }
}

/// 外部 Agent：在 herdr-core 终端里常驻的任意 CLI；状态完全来自 herdr（程序自身上报的 OSC 7501）
public struct ExternalAgent: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    /// 首次启动命令（首个元素为入口命令名或绝对路径）；`{session_id}` 在启动与恢复时替换为会话 ID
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

    // MARK: - 内置 Agent（默认信任；均可在设置中覆盖）

    public static let claudeCode = ExternalAgent(
        id: "claude-code",
        name: "Claude Code",
        // `{session_id}` 替换为记录的外部会话 ID，无记录时用 Bot 的有效会话 UUID
        command: ["claude", "--session-id", "{session_id}"],
        resumeCommand: ["claude", "--resume", "{session_id}"],
        integration: .claudeCode,
        isBuiltin: true
    )

    public static let codex = ExternalAgent(
        id: "codex",
        name: "Codex",
        // 信任用户已配置的钩子：Codex 不上报状态，钩子审查弹窗会让 Bot 卡住且无法感知。
        // 不加 --approve-for-me：用户 alias 常已带上，重复会让 codex 报错退出；自动批准交给用户自己的 codex 配置
        command: ["codex", "--dangerously-bypass-hook-trust"],
        // `{session_id}` 替换为记录的外部会话 ID，无记录时回退为 --last 恢复最近一次会话
        resumeCommand: ["codex", "resume", "{session_id}", "--dangerously-bypass-hook-trust"],
        integration: .codex,
        isBuiltin: true
    )

    public static let agy = ExternalAgent(
        id: "agy",
        name: "Antigravity",
        command: ["agy"],
        // `{session_id}` 替换为记录的外部会话 ID，无记录时 --conversation {session_id} 回退为 --continue
        resumeCommand: ["agy", "--conversation", "{session_id}"],
        integration: .agy,
        isBuiltin: true
    )

    public static let pi = ExternalAgent(
        id: "pi",
        name: "Pi",
        // --session-id：该目录下有这个 ID 的会话就恢复，没有就新建，启动与恢复共用
        command: ["pi", "--session-id", "{session_id}"],
        integration: .pi,
        isBuiltin: true
    )

    public static let builtins: [ExternalAgent] = [.claudeCode, .codex, .agy, .pi]
}
