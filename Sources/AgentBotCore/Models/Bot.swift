import Foundation

public extension String {
    /// 生成安全的文件目录 / 会话名 slug
    func agentBotSlug(fallback: String) -> String {
        let slug = lowercased()
            .replacingOccurrences(of: " ", with: "-")
            .filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        return slug.isEmpty ? fallback : slug
    }
}

/// Bot 运行状态（对齐 herdr-core / OSC 7501 状态语义）
public enum BotRuntimeState: String, Codable, Sendable {
    case idle
    case working
    case blocked
    /// 在运行但程序不上报状态（herdr 无法得知它在做什么）
    case running
    case offline

    public var title: String {
        switch self {
        case .idle: return "空闲"
        case .working: return "工作中"
        case .blocked: return "等待确认"
        case .running: return "运行中"
        case .offline: return "未启动"
        }
    }
}

/// Bot 阻塞时需要用户处理的事项（OSC 7501 blocked 的 kind 与 msg）
public struct BotBlockedPrompt: Equatable, Sendable {
    public enum Kind: String, Sendable {
        /// 需要用户回答问题
        case question
        /// 需要批准某个操作
        case permission
        /// 需要登录或提供凭据
        case auth
        /// 程序没有说明原因
        case unknown
    }

    public var kind: Kind
    public var message: String?

    public init(kind: Kind, message: String?) {
        self.kind = kind
        self.message = message
    }
}

/// 一次状态查询的完整结果
public struct BotRuntimeStatus: Equatable, Sendable {
    public var state: BotRuntimeState
    public var blocked: BotBlockedPrompt?
    /// 程序上报的一句话说明（正在做什么 / 等待什么 / 完成了什么）
    public var message: String?

    public init(state: BotRuntimeState, blocked: BotBlockedPrompt? = nil, message: String? = nil) {
        self.state = state
        self.blocked = blocked
        self.message = message
    }

    public static let offline = BotRuntimeStatus(state: .offline)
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
    /// 使用的外部 Agent id（见 ExternalAgent）
    public var agentId: String
    public var workspacePath: String
    public var herdrSessionName: String
    public var memoryNamespace: String
    public var enabledMCPs: [String]
    public var enabledSkills: [String]
    public var createdAt: Date
    public var summary: String?
    /// 头像：一个 emoji，或 AgentBot 头像目录中的图片路径；为空时显示名字首字
    public var avatar: String?
    /// 是否为 lead：唯一拥有创建与管理其他 Bot 工具的 Bot
    public var isLead: Bool
    /// Agent 会话里是否已有对话（决定启动时是否恢复上次会话）
    public var hasConversation: Bool

    public init(
        id: String = UUID().uuidString.lowercased(),
        name: String,
        agentId: String,
        workspacePath: String,
        herdrSessionName: String? = nil,
        memoryNamespace: String? = nil,
        enabledMCPs: [String] = [],
        enabledSkills: [String] = [BotStore.builtinInboxSkillName],
        createdAt: Date = Date(),
        summary: String? = nil,
        avatar: String? = nil,
        isLead: Bool = false,
        hasConversation: Bool = false
    ) {
        self.id = id
        self.name = name
        self.agentId = agentId
        self.workspacePath = workspacePath
        let safeSlug = name.agentBotSlug(fallback: String(id.prefix(8)))
        self.herdrSessionName = herdrSessionName ?? "bot-\(safeSlug)"
        self.memoryNamespace = memoryNamespace ?? "bot-\(safeSlug)"
        self.enabledMCPs = enabledMCPs
        self.enabledSkills = enabledSkills
        self.createdAt = createdAt
        self.summary = summary
        self.avatar = avatar
        self.isLead = isLead
        self.hasConversation = hasConversation
    }
}
