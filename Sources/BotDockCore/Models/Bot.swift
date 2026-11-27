import Foundation

public extension String {
    /// 生成安全的文件目录 / 会话名 slug
    func botDockSlug(fallback: String) -> String {
        let slug = lowercased()
            .replacingOccurrences(of: " ", with: "-")
            .filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        return slug.isEmpty ? fallback : slug
    }
}

/// 支持的底层 Agent 引擎（声明式描述 CLI 与工作区结构差异，新增引擎只需扩充枚举属性）
public enum AgentEngine: String, Codable, CaseIterable, Sendable, Identifiable {
    case agy = "agy"
    case claudeCode = "claude-code"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .agy: return "Antigravity (agy)"
        case .claudeCode: return "Claude Code"
        }
    }

    public var executableName: String {
        switch self {
        case .agy: return "agy"
        case .claudeCode: return "claude"
        }
    }

    /// 工作区指令文件名
    public var instructionsFileName: String {
        switch self {
        case .agy: return "AGENTS.md"
        case .claudeCode: return "CLAUDE.md"
        }
    }

    /// 工作区共享 Skills 软链目标子目录
    public var skillsRelativePath: String {
        switch self {
        case .agy: return ".agents/skills"
        case .claudeCode: return ".claude/skills"
        }
    }

    /// 工作区级 MCP 配置文件相对路径（nil 表示该引擎不读取工作区根 MCP 文件）
    public var mcpConfigRelativePath: String? {
        switch self {
        case .agy: return nil
        case .claudeCode: return ".mcp.json"
        }
    }

    /// 交互式驻留启动命令
    public var interactiveLaunchCommand: [String] {
        [executableName]
    }

    /// 无 herdr-core 时的单次兜底执行命令
    public func oneShotCommand(message: String) -> [String] {
        switch self {
        case .agy: return ["agy", "-p", message, "--continue"]
        case .claudeCode: return ["claude", "-p", message]
        }
    }

    public var isInstalled: Bool {
        ProcessRunner.findExecutable(executableName) != nil
    }
}

/// Bot 运行状态（对齐 herdr-core 状态语义）
public enum BotRuntimeState: String, Codable, Sendable {
    case idle
    case working
    case blocked
    case offline

    public var title: String {
        switch self {
        case .idle: return "空闲"
        case .working: return "工作中"
        case .blocked: return "等待确认"
        case .offline: return "未启动"
        }
    }
}

/// 共享 MCP 服务配置项
public struct SharedMCPServer: Codable, Equatable, Sendable, Identifiable {
    public var id: String { name }
    public var name: String
    public var command: String
    public var args: [String]
    public var env: [String: String]
    public var enabledByDefault: Bool

    public init(
        name: String,
        command: String,
        args: [String] = [],
        env: [String: String] = [:],
        enabledByDefault: Bool = true
    ) {
        self.name = name
        self.command = command
        self.args = args
        self.env = env
        self.enabledByDefault = enabledByDefault
    }
}

/// 一个 Bot 对应一个持久化 Agent 会话与独立工作目录
public struct Bot: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public var name: String
    public var engine: AgentEngine
    public var workspacePath: String
    public var herdrSessionName: String
    public var memoryNamespace: String
    public var enabledMCPs: [String]
    public var enabledSkills: [String]
    public var createdAt: Date
    public var summary: String?
    public var isOnboarding: Bool

    public init(
        id: String = UUID().uuidString.lowercased(),
        name: String,
        engine: AgentEngine,
        workspacePath: String,
        herdrSessionName: String? = nil,
        memoryNamespace: String? = nil,
        enabledMCPs: [String] = [BotStore.builtinMemoryMCPName],
        enabledSkills: [String] = [BotStore.builtinInboxSkillName],
        createdAt: Date = Date(),
        summary: String? = nil,
        isOnboarding: Bool = false
    ) {
        self.id = id
        self.name = name
        self.engine = engine
        self.workspacePath = workspacePath
        let safeSlug = name.botDockSlug(fallback: String(id.prefix(8)))
        self.herdrSessionName = herdrSessionName ?? "bot-\(safeSlug)"
        self.memoryNamespace = memoryNamespace ?? "bot-\(safeSlug)"
        self.enabledMCPs = enabledMCPs
        self.enabledSkills = enabledSkills
        self.createdAt = createdAt
        self.summary = summary
        self.isOnboarding = isOnboarding
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        // 旧配置若残留未实现的引擎标识，平滑回退到 .agy
        if let rawEngine = try? c.decode(String.self, forKey: .engine),
           let parsed = AgentEngine(rawValue: rawEngine) {
            engine = parsed
        } else {
            engine = .agy
        }
        workspacePath = try c.decode(String.self, forKey: .workspacePath)
        herdrSessionName = try c.decode(String.self, forKey: .herdrSessionName)
        memoryNamespace = try c.decode(String.self, forKey: .memoryNamespace)
        enabledMCPs = (try? c.decode([String].self, forKey: .enabledMCPs)) ?? []
        enabledSkills = (try? c.decode([String].self, forKey: .enabledSkills)) ?? [BotStore.builtinInboxSkillName]
        createdAt = (try? c.decode(Date.self, forKey: .createdAt)) ?? Date()
        summary = try c.decodeIfPresent(String.self, forKey: .summary)
        isOnboarding = try c.decodeIfPresent(Bool.self, forKey: .isOnboarding) ?? false
    }
}
