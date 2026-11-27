import Foundation

/// 支持的底层 Agent 引擎类型
public enum AgentEngine: String, Codable, CaseIterable, Sendable, Identifiable {
    case claudeCode = "claude-code"
    case agy = "agy"
    case codex = "codex"
    case hermes = "hermes"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .claudeCode: return "Claude Code"
        case .agy: return "Antigravity (agy)"
        case .codex: return "Codex"
        case .hermes: return "Hermes"
        }
    }

    /// 引擎 CLI 可执行文件名
    public var executableName: String {
        switch self {
        case .claudeCode: return "claude"
        case .agy, .codex, .hermes: return rawValue
        }
    }

    /// MVP 第一阶段是否已完成完整适配
    public var isFullAdapterReady: Bool {
        switch self {
        case .claudeCode, .agy: return true
        case .codex, .hermes: return false
        }
    }
}

/// Bot 运行状态（对齐 herdr-core 状态语义）
public enum BotRuntimeState: String, Codable, Sendable {
    case idle
    case working
    case blocked
    case offline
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

/// 对外暴露的 Bot 模型：一个 Bot 对应一个持久化 Agent 会话与独立工作目录
public struct Bot: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public var name: String
    public var engine: AgentEngine
    public var workspacePath: String
    /// 对应 herdr-core 中的会话名称
    public var herdrSessionName: String
    /// 挂载的共享记忆 MCP 命名空间（为空则使用全局命名空间）
    public var memoryNamespace: String
    /// 启用的共享 MCP 名称列表
    public var enabledMCPs: [String]
    /// 启用的共享 Skill 名称列表
    public var enabledSkills: [String]
    public var createdAt: Date
    /// 一句话职责描述（对话引导创建时由 agent 写回）
    public var summary: String?
    /// 是否仍处于对话引导创建阶段
    public var isOnboarding: Bool

    public init(
        id: String = UUID().uuidString.lowercased(),
        name: String,
        engine: AgentEngine,
        workspacePath: String,
        herdrSessionName: String? = nil,
        memoryNamespace: String? = nil,
        enabledMCPs: [String] = ["ai-memory"],
        enabledSkills: [String] = ["botdock-inbox"],
        createdAt: Date = Date(),
        summary: String? = nil,
        isOnboarding: Bool = false
    ) {
        self.id = id
        self.name = name
        self.engine = engine
        self.workspacePath = workspacePath
        let slug = name
            .lowercased()
            .replacingOccurrences(of: " ", with: "-")
            .filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        let safeSlug = slug.isEmpty ? String(id.prefix(8)) : slug
        self.herdrSessionName = herdrSessionName ?? "bot-\(safeSlug)"
        self.memoryNamespace = memoryNamespace ?? "bot-\(safeSlug)"
        self.enabledMCPs = enabledMCPs
        self.enabledSkills = enabledSkills
        self.createdAt = createdAt
        self.summary = summary
        self.isOnboarding = isOnboarding
    }

    /// 兼容旧版 bots.json：新增字段缺省时取默认值
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        engine = try c.decode(AgentEngine.self, forKey: .engine)
        workspacePath = try c.decode(String.self, forKey: .workspacePath)
        herdrSessionName = try c.decode(String.self, forKey: .herdrSessionName)
        memoryNamespace = try c.decode(String.self, forKey: .memoryNamespace)
        enabledMCPs = try c.decode([String].self, forKey: .enabledMCPs)
        enabledSkills = try c.decode([String].self, forKey: .enabledSkills)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        summary = try c.decodeIfPresent(String.self, forKey: .summary)
        isOnboarding = try c.decodeIfPresent(Bool.self, forKey: .isOnboarding) ?? false
    }
}
