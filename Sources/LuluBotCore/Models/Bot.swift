import Foundation

public extension String {
    /// 生成安全的文件目录 / 会话名 slug
    /// 生成 herdr 终端名、目录名可用的 slug：中文转拼音，只保留 a-z 0-9 -，最长 maxSlugLength
    func luluBotSlug(fallback: String) -> String {
        // 系统转写会给每个汉字的拼音之间加空格（鹿鹿 → lù lù）：连续汉字拼成一个词，只在与其他文字交界处断开
        var joined = ""
        var previousIsHan = false
        for character in self {
            let isHan = character.unicodeScalars.allSatisfy(\.properties.isIdeographic)
            if isHan != previousIsHan, !joined.isEmpty { joined.append(" ") }
            if isHan {
                let syllable = String(character).applyingTransform(.toLatin, reverse: false) ?? String(character)
                joined.append(syllable.filter { !$0.isWhitespace })
            } else {
                joined.append(character)
            }
            previousIsHan = isHan
        }
        let latin = (joined.applyingTransform(.toLatin, reverse: false) ?? joined)
            .applyingTransform(.stripDiacritics, reverse: false) ?? joined
        let words = latin.lowercased()
            .split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }
        let slug = String(words.joined(separator: "-").prefix(String.maxSlugLength))
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return slug.isEmpty ? fallback : slug
    }

    /// slug 最大长度：herdr 终端名上限 32，预留 "bot-" 前缀与重名序号
    static let maxSlugLength = 24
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
        case .idle: return L("空闲", "Idle")
        case .working: return L("工作中", "Working")
        case .blocked: return L("等待确认", "Needs Input")
        case .running: return L("运行中", "Running")
        case .offline: return L("未启动", "Offline")
        }
    }
}

/// Bot 阻塞时需要用户处理的事项（OSC 7501 blocked 的 kind 与 msg）
public struct BotBlockedPrompt: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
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

/// 阻塞提醒判定：只提醒真正需要用户处理的阻塞，同一次阻塞只提醒一次。
/// 鹿鹿正在代为确认（启动时的目录信任）或 Agent 自己在等待（如 Antigravity 上报的登录）时先不打扰，处理不掉才提醒
public struct BlockedAlertTracker: Sendable {
    /// Agent 自己在等待的登录（auth）阻塞，超过该时长仍未恢复才提醒（秒）
    public static let selfResolvingGrace: TimeInterval = 30

    /// 已提醒过、仍处于同一次阻塞的终端
    private var alerted: Set<String> = []

    public init() {}

    /// 本次状态是否需要提醒用户
    public mutating func shouldAlert(terminal: String, status: BotRuntimeStatus, autoConfirming: Bool, now: Date = Date()) -> Bool {
        guard status.state == .blocked else {
            alerted.remove(terminal)
            return false
        }
        guard !autoConfirming, Self.recheckDelay(for: status, now: now) == nil else { return false }
        return alerted.insert(terminal).inserted
    }

    /// 登录阻塞仍在宽限期内时，距到期还有多久（到期需再查一次状态）；其余情况为 nil
    public static func recheckDelay(for status: BotRuntimeStatus, now: Date = Date()) -> TimeInterval? {
        guard status.state == .blocked, status.blocked?.kind == .auth else { return nil }
        let remaining = selfResolvingGrace - now.timeIntervalSince(status.statusSince ?? now)
        return remaining > 0 ? remaining : nil
    }
}

/// 一次状态查询的完整结果（直接映射 herdr-core 终端快照与 OSC 7501 字段）
public struct BotRuntimeStatus: Codable, Equatable, Sendable {
    /// herdr 事件流使用的终端地址
    public var address: String?
    public var state: BotRuntimeState
    public var blocked: BotBlockedPrompt?
    /// 程序上报的一句话说明（正在做什么 / 等待什么 / 完成了什么）
    public var message: String?
    /// 已完成的交互轮次（herdr 每次离开 working 自增）
    public var turn: Int?
    /// 终端 OSC 标题（如 Claude Code 自动生成的当前主题摘要）
    public var title: String?
    /// 当前状态开始时间（来自 herdr status_ms，跨 App 重启保持准确）
    public var statusSince: Date?
    /// 终端启动时间（来自 herdr created_ms）
    public var createdAt: Date?
    /// 程序上报的进度百分比（0..100，可选）
    public var progress: Int?
    /// 前台正在运行的子命令摘要（如 `swift test`、`git diff`，用于不报 OSC 7501 的 Agent 透视）
    public var foregroundCommand: String?
    /// 前台进程实时工作目录
    public var foregroundCwd: String?
    /// 终端退出码（仅 finished 状态）
    public var exitCode: Int32?
    /// 终端结束原因（exited / killed / holder_lost / stopped_by_restart 等）
    public var exitReason: String?
    /// 程序上报的报错（OSC 7501 状态为 error，如用量耗尽、鉴权失败），此时 state 为 idle
    public var errorMessage: String?
    /// 启动该终端的 LuluBot 构建标识（终端标签）；不一致说明会话里仍是旧版 lulubot-mcp
    public var buildId: String?
    /// 当前正在该会话中执行的定时任务 ID（用于双端精确归属对应定时任务行的运行状态）
    public var activeScheduleId: String?

    public init(
        state: BotRuntimeState,
        blocked: BotBlockedPrompt? = nil,
        message: String? = nil,
        turn: Int? = nil,
        title: String? = nil,
        statusSince: Date? = nil,
        createdAt: Date? = nil,
        progress: Int? = nil,
        foregroundCommand: String? = nil,
        foregroundCwd: String? = nil,
        exitCode: Int32? = nil,
        exitReason: String? = nil,
        errorMessage: String? = nil,
        activeScheduleId: String? = nil
    ) {
        self.state = state
        self.blocked = blocked
        self.message = message
        self.turn = turn
        self.title = title
        self.statusSince = statusSince
        self.createdAt = createdAt
        self.progress = progress
        self.foregroundCommand = foregroundCommand
        self.foregroundCwd = foregroundCwd
        self.errorMessage = errorMessage
        self.exitCode = exitCode
        self.exitReason = exitReason
        self.activeScheduleId = activeScheduleId
    }

    public static let offline = BotRuntimeStatus(state: .offline)

    /// 结合进行中任务与实时过程活动，推导用于界面展示的运行状态
    public func resolving(
        hasPendingTasks: Bool,
        agentIntegration: AgentIntegration?,
        agentName: String?,
        activity: BotActivity?,
        now: Date = Date()
    ) -> BotRuntimeStatus {
        if state == .blocked { return self }
        var resolved = self
        // agy 与 Pi 的 OSC 7501 status.msg 持续上报的是整个会话的标题（如 "Simple Greeting"），并非当前步骤文案，仅保留状态不展示该文案
        if agentIntegration == .agy || agentIntegration == .pi {
            resolved.message = nil
        }
        if hasPendingTasks {
            resolved.state = .working
            if state == .offline {
                let name = agentName ?? "Agent"
                resolved.message = L("启动 \(name)", "Starting \(name)")
                return resolved
            }
        } else if resolved.state != .working {
            return resolved
        }
        let reportedMessage = resolved.message?.trimmingCharacters(in: .whitespacesAndNewlines)
        let reported = (reportedMessage?.isEmpty == false) ? reportedMessage : nil
        guard let activity else {
            resolved.message = reported
            return resolved
        }
        let shown = activity.displayed(at: now)
        let toolMessage = shown.kind != .thinking ? shown.localizedMessage : nil
        if let reported {
            // 优先级 1：herdr 自报状态作为主文案，钩子工具动作（含最短展示保留期）整合在同一行
            resolved.message = toolMessage.map { Self.mergedStatusMessage(reported: reported, tool: $0) } ?? reported
        } else if let toolMessage {
            // 优先级 2：无自报状态时展示钩子工具动作
            resolved.message = toolMessage
        } else {
            // 优先级 3：无自报状态与工具动作时，有前台命令则置空 message 回落到前台命令，否则展示思考中
            let hasForeground = !(resolved.foregroundCommand?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            resolved.message = hasForeground ? nil : shown.localizedMessage
        }
        return resolved
    }

    /// 单行整合自报状态与工具动作；两者相同或互相包含时只保留自报状态，避免重复
    private static func mergedStatusMessage(reported: String, tool: String) -> String {
        if reported == tool || reported.contains(tool) || tool.contains(reported) {
            return reported
        }
        return "\(reported) · \(tool)"
    }
}

extension BotRuntimeStatus {
    /// 思考态一行的文案：等用户处理时为「等待你确认」，否则为思考中的动作
    public func thinkingLabel(agentName: String?, isWaitingForUser: Bool) -> String {
        isWaitingForUser ? L("等待你确认", "Waiting for you") : thinkingLabel(agentName: agentName)
    }

    /// 思考态文案：Agent 上报的说明 → 前台子命令 → 「思考中」
    public func thinkingLabel(agentName: String?) -> String {
        switch state {
        case .working:
            if let msg = message?.trimmingCharacters(in: .whitespacesAndNewlines), !msg.isEmpty {
                return msg
            }
            if let foregroundCommand {
                return L("运行 \(foregroundCommand)", "Running \(foregroundCommand)")
            }
            return L("思考中", "Thinking")
        case .offline:
            return L("启动 \(agentName ?? "Agent")", "Starting \(agentName ?? "Agent")")
        case .running:
            if let foregroundCommand {
                return L("运行 \(foregroundCommand)", "Running \(foregroundCommand)")
            }
            return L("思考中", "Thinking")
        case .idle, .blocked:
            return L("思考中", "Thinking")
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

/// 全局快捷键：Carbon 虚拟键码 + 修饰键掩码，附录制时生成的显示文本（如「⌃⌥W」）
public struct HotKeyCombo: Codable, Hashable, Sendable {
    public var keyCode: UInt32
    public var modifiers: UInt32
    public var display: String

    public init(keyCode: UInt32, modifiers: UInt32, display: String) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.display = display
    }

    /// 是否与另一组按键相同（忽略显示文本）
    public func conflicts(with other: HotKeyCombo) -> Bool {
        keyCode == other.keyCode && modifiers == other.modifiers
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
    /// 头像：一个 emoji，或 LuluBot 头像目录中的图片路径；为空时显示名字首字
    public var avatar: String?
    /// 是否为 lead：唯一拥有创建与管理其他 Bot 工具的 Bot
    public var isLead: Bool
    /// 是否置顶：置顶会话排在会话列表最前
    public var isPinned: Bool
    /// Agent 会话里是否已有对话（决定启动时是否恢复上次会话）
    public var hasConversation: Bool
    /// 当前外部 Agent 会话 ID（重置上下文后轮换为新 UUID，避免 Claude Code `--session-id` 复用旧上下文）
    public var sessionId: String?
    /// 该 Bot 专属的全局唤起快捷键（为空时不绑定，按下直接切换该 Bot 独立窗口）
    public var hotKey: HotKeyCombo?
    /// 该 Bot 绑定的 IM 渠道配置（如飞书机器人）
    public var imChannels: [IMChannelConfig]
    /// 该 Bot 显式关闭的可选内置 MCP 工具组（新建 Bot 默认只启用记忆、Bot 协作与交互卡片；`.core` 不可关闭）
    public var disabledToolGroups: Set<BotToolGroup>
    /// 定时任务独立后台会话使用的外部 Agent id，nil 时跟随主会话
    public var scheduleAgentId: String?
    /// 指定的模型 ID（nil 或空时跟随外部 Agent 默认模型）
    public var model: String?
    /// 指定的思考/推理等级（effort，nil 或空时跟随外部 Agent 默认等级）
    public var effort: String?

    /// 传给外部 Agent 的有效会话 UUID（旧记录未设置时兼容沿用 Bot.id）
    public var effectiveSessionId: String {
        sessionId ?? id
    }

    public init(
        id: String = UUID().uuidString.lowercased(),
        name: String,
        agentId: String,
        workspacePath: String,
        herdrSessionName: String? = nil,
        memoryNamespace: String? = nil,
        enabledMCPs: [String] = [],
        enabledSkills: [String] = [],
        createdAt: Date = Date(),
        summary: String? = nil,
        avatar: String? = nil,
        isLead: Bool = false,
        isPinned: Bool = false,
        hasConversation: Bool = false,
        sessionId: String? = nil,
        hotKey: HotKeyCombo? = nil,
        imChannels: [IMChannelConfig] = [],
        disabledToolGroups: Set<BotToolGroup> = BotToolGroup.defaultDisabledGroups,
        scheduleAgentId: String? = nil,
        model: String? = nil,
        effort: String? = nil
    ) {
        self.id = id
        self.name = name
        self.agentId = agentId
        self.workspacePath = workspacePath
        let safeSlug = name.luluBotSlug(fallback: String(id.prefix(8)))
        self.herdrSessionName = herdrSessionName ?? "bot-\(safeSlug)"
        self.memoryNamespace = memoryNamespace ?? "bot-\(safeSlug)"
        self.enabledMCPs = enabledMCPs
        self.enabledSkills = enabledSkills
        self.createdAt = createdAt
        self.summary = summary
        self.avatar = avatar
        self.isLead = isLead
        self.isPinned = isPinned
        self.hasConversation = hasConversation
        self.sessionId = sessionId
        self.hotKey = hotKey
        self.imChannels = imChannels
        self.disabledToolGroups = disabledToolGroups.filter { !$0.isRequired }
        self.scheduleAgentId = scheduleAgentId
        self.model = model
        self.effort = effort
    }
}

extension Bot {
    /// 鹿鹿角色头像的内置标识：显示完整的鹿鹿形象（圆脸 + 耳朵 + 鹿角），不裁圆框
    public static let luluAvatar = "builtin:lulu"
    /// 首次引导创建 Lead 时的默认名字：中文鹿鹿、英文 Lulu，不随应用名（LuluBot）变化；之后用户可以换 Lead 或改名
    public static let defaultLeadName = "Lulu"

    /// 是否显示鹿鹿角色头像
    public var usesLuluAvatar: Bool {
        avatar == Self.luluAvatar
    }

    /// 容错解码：旧版本写入的记录缺少后加的字段时取默认值
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        agentId = try c.decode(String.self, forKey: .agentId)
        workspacePath = try c.decode(String.self, forKey: .workspacePath)
        herdrSessionName = try c.decode(String.self, forKey: .herdrSessionName)
        memoryNamespace = try c.decode(String.self, forKey: .memoryNamespace)
        enabledMCPs = try c.decode([String].self, forKey: .enabledMCPs)
        enabledSkills = try c.decode([String].self, forKey: .enabledSkills)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        summary = try c.decodeIfPresent(String.self, forKey: .summary)
        avatar = try c.decodeIfPresent(String.self, forKey: .avatar)
        isLead = try c.decode(Bool.self, forKey: .isLead)
        isPinned = try c.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
        hasConversation = try c.decode(Bool.self, forKey: .hasConversation)
        sessionId = try c.decodeIfPresent(String.self, forKey: .sessionId)
        hotKey = try c.decodeIfPresent(HotKeyCombo.self, forKey: .hotKey)
        imChannels = try c.decodeIfPresent([IMChannelConfig].self, forKey: .imChannels) ?? []
        let rawDisabled = try c.decodeIfPresent([String].self, forKey: .disabledToolGroups)
            ?? BotToolGroup.defaultDisabledGroups.map(\.rawValue)
        disabledToolGroups = Set(rawDisabled.compactMap(BotToolGroup.init(rawValue:)).filter { !$0.isRequired })
        scheduleAgentId = try c.decodeIfPresent(String.self, forKey: .scheduleAgentId)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        let decodedEffort = try c.decodeIfPresent(String.self, forKey: .effort)
        if let decodedEffort, !decodedEffort.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            effort = decodedEffort
        } else {
            // 兼容旧版持久化数据里的 thinkingLevel 字段
            enum LegacyEffortCodingKey: String, CodingKey { case thinkingLevel }
            let legacy = try decoder.container(keyedBy: LegacyEffortCodingKey.self)
            effort = try legacy.decodeIfPresent(String.self, forKey: .thinkingLevel)
        }
    }

    /// 判断某个内置 MCP 工具组对当前 Bot 是否开启（核心组始终开启）
    public func isToolGroupEnabled(_ group: BotToolGroup) -> Bool {
        group.isRequired || !disabledToolGroups.contains(group)
    }

    /// 返回切换指定可选工具组后的 Bot 副本（核心组始终保持开启）
    public func togglingToolGroup(_ group: BotToolGroup, enabled: Bool) -> Bot {
        guard !group.isRequired else { return self }
        var copy = self
        if enabled {
            copy.disabledToolGroups.remove(group)
        } else {
            copy.disabledToolGroups.insert(group)
        }
        return copy
    }

    /// 查找指定类型的 IM 渠道配置
    public func imChannel(kind: IMChannelKind) -> IMChannelConfig? {
        imChannels.first { $0.kind == kind }
    }
}

// MARK: - 群会话与定时任务后台会话

extension Bot {
    /// 启动 Agent 时带上的环境变量：值是该会话的 herdr 终端名，钩子据此把 Agent 自己的会话 id 记到对应终端
    public static let sessionKeyEnvName = "LULUBOT_SESSION_KEY"

    /// 该 Bot 在某个群里的独立会话：Bot id、工作目录、记忆都不变，只换 herdr 终端与 Agent 会话，与单聊、其他群的上下文互不串
    /// - hasConversation：该群会话是否已记下 Agent 会话 id（之后按 id 恢复）
    public func groupSession(groupId: String, hasConversation: Bool) -> Bot {
        var session = self
        session.herdrSessionName = Self.groupSessionName(base: herdrSessionName, groupId: groupId)
        session.sessionId = Self.derivedSessionId(botId: id, scope: groupId)
        session.hasConversation = hasConversation
        return session
    }

    /// 群会话的终端名：`<Bot 终端名>-g<群 id 前缀>`
    public static func groupSessionName(base: String, groupId: String) -> String {
        "\(base)-g\(groupId.prefix(groupSessionIdLength))"
    }

    /// 群会话终端名里群 id 前缀的位数
    static let groupSessionIdLength = 6

    /// 独立定时任务专用的后台会话：一个任务一条会话；Bot id、工作目录、记忆与 MCP 身份不变，换 herdr 终端与 Agent 会话，
    /// Agent 可单独指定（scheduleAgentId），会话 id 随任务的会话代数轮换（跑满轮次后换新会话）
    /// - hasConversation：该会话是否已记下 Agent 会话 id（之后按 id 恢复）
    public func scheduleSession(for schedule: BotSchedule, hasConversation: Bool) -> Bot {
        var session = self
        session.agentId = scheduleAgentId ?? agentId
        session.herdrSessionName = Self.scheduleSessionName(base: herdrSessionName, scheduleId: schedule.id)
        session.sessionId = Self.derivedSessionId(botId: id, scope: "\(Self.scheduleSessionScope)/\(schedule.id)/\(schedule.sessionEpoch)")
        session.hasConversation = hasConversation
        return session
    }

    /// 独立定时任务后台会话的终端名：`<Bot 终端名>-sched-<任务 id 的短哈希>`；herdr 终端名最多 32 个字符，任务 id 太长不能直接拼
    public static func scheduleSessionName(base: String, scheduleId: String) -> String {
        let digest = MD5.hash(Data(scheduleId.utf8)).prefix(scheduleSessionHashBytes)
        return "\(base)\(scheduleSessionMarker)\(digest.map { String(format: "%02x", $0) }.joined())"
    }

    /// 是否为该 Bot 的独立定时任务后台会话终端名
    public static func isScheduleSessionName(_ name: String, base: String) -> Bool {
        name.hasPrefix("\(base)\(scheduleSessionMarker)")
    }

    /// 定时任务后台会话可用的可选工具组白名单：排除定时任务（防止自我繁殖死循环）、交互卡片（后台无人响应会卡住）、
    /// Bot 协作（防止互相触发）与编码子代理（子代理归属主会话，后台会话里起会错位）
    static let scheduleSessionToolGroups: Set<BotToolGroup> = [.artifacts, .memory, .appleServices]

    /// lulubot 工具的调用方：定时任务后台会话按白名单与 Bot 自身开关取交集，其余会话按 Bot 自己的开关
    /// - sessionKey：MCP 请求带来的会话终端名，缺省视为主会话
    public func mcpCaller(sessionKey: String?) -> Bot {
        guard let sessionKey, Self.isScheduleSessionName(sessionKey, base: herdrSessionName) else { return self }
        var caller = self
        caller.disabledToolGroups.formUnion(Set(BotToolGroup.optionalGroups).subtracting(Self.scheduleSessionToolGroups))
        return caller
    }

    /// 独立定时任务后台会话终端名中的标记段（`<Bot 终端名>-sched-…`）
    static let scheduleSessionMarker = "-sched-"
    /// 定时任务会话终端名里任务 id 哈希取的字节数（4 字节即 8 位十六进制）
    private static let scheduleSessionHashBytes = 4
    /// 定时任务后台会话派生 UUID 的作用域标识
    private static let scheduleSessionScope = "schedule"

    static func derivedSessionId(botId: String, scope: String) -> String {
        var bytes = MD5.hash(Data("\(botId)/\(scope)".utf8))
        // 标成 RFC 4122 第 3 版（基于名字的 MD5）UUID
        bytes[6] = (bytes[6] & 0x0F) | 0x30
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        let uuid = UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                               bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
        return uuid.uuidString.lowercased()
    }
}

