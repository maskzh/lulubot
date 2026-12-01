import Foundation

/// IM 渠道类型（抽象扩展点：首期接入飞书，后续可扩展 Slack / Telegram / 钉钉等）
public enum IMChannelKind: String, Codable, CaseIterable, Sendable, Identifiable {
    case feishu

    public var id: String { rawValue }

    /// 界面展示名称
    public var displayName: String {
        switch self {
        case .feishu: return L("飞书", "Feishu")
        }
    }
}

/// 飞书开放平台服务区域
public enum FeishuDomain: String, Codable, CaseIterable, Sendable, Identifiable {
    /// 中国版飞书（open.feishu.cn）
    case feishu
    /// 国际版 Lark（open.larksuite.com）
    case lark

    public var id: String { rawValue }

    public var baseURL: String {
        switch self {
        case .feishu: return "https://open.feishu.cn"
        case .lark: return "https://open.larksuite.com"
        }
    }

    public var displayName: String {
        switch self {
        case .feishu: return L("飞书（中国版）", "Feishu (China)")
        case .lark: return L("Lark（国际版）", "Lark (Global)")
        }
    }
}

/// 飞书渠道凭据与连接配置
public struct FeishuChannelConfig: Codable, Equatable, Hashable, Sendable {
    public var appId: String
    public var appSecret: String
    public var domain: FeishuDomain

    public init(appId: String = "", appSecret: String = "", domain: FeishuDomain = .feishu) {
        self.appId = appId
        self.appSecret = appSecret
        self.domain = domain
    }

    /// 凭据是否已填写完整
    public var isConfigured: Bool {
        !appId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !appSecret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        appId = try c.decodeIfPresent(String.self, forKey: .appId) ?? ""
        appSecret = try c.decodeIfPresent(String.self, forKey: .appSecret) ?? ""
        domain = try c.decodeIfPresent(FeishuDomain.self, forKey: .domain) ?? .feishu
    }
}

/// IM 渠道的触发范围配置
public enum IMChatScope: String, Codable, CaseIterable, Sendable, Identifiable {
    /// 仅单聊
    case directOnly
    /// 单聊 + 群聊 @Bot
    case directAndGroupMention

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .directOnly: return L("仅单聊", "Direct messages only")
        case .directAndGroupMention: return L("单聊与群聊 @", "Direct & group @mentions")
        }
    }
}

/// 单个 IM 渠道的行为策略（全部可配置，不写死）
public struct IMChannelPolicy: Codable, Equatable, Hashable, Sendable {
    /// 触发范围：单聊或单聊+群聊@
    public var chatScope: IMChatScope
    /// 是否将 IM 消息与回复同步展示在 LuluBot 桌面端对话流中
    public var showInDesktopTranscript: Bool
    /// 是否下载并附入 IM 发来的图片附件
    public var receiveImages: Bool

    public init(
        chatScope: IMChatScope = .directAndGroupMention,
        showInDesktopTranscript: Bool = true,
        receiveImages: Bool = true
    ) {
        self.chatScope = chatScope
        self.showInDesktopTranscript = showInDesktopTranscript
        self.receiveImages = receiveImages
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        chatScope = try c.decodeIfPresent(IMChatScope.self, forKey: .chatScope) ?? .directAndGroupMention
        showInDesktopTranscript = try c.decodeIfPresent(Bool.self, forKey: .showInDesktopTranscript) ?? true
        receiveImages = try c.decodeIfPresent(Bool.self, forKey: .receiveImages) ?? true
    }
}

/// 挂载在单个 Bot 上的 IM 渠道配置项
public struct IMChannelConfig: Codable, Equatable, Hashable, Sendable, Identifiable {
    /// 渠道配置唯一 ID（同 Bot 内按渠道类型区分，例如 "feishu"）
    public let id: String
    public let kind: IMChannelKind
    public var enabled: Bool
    public var policy: IMChannelPolicy
    public var feishu: FeishuChannelConfig?

    public init(
        id: String? = nil,
        kind: IMChannelKind,
        enabled: Bool = true,
        policy: IMChannelPolicy = IMChannelPolicy(),
        feishu: FeishuChannelConfig? = nil
    ) {
        self.id = id ?? kind.rawValue
        self.kind = kind
        self.enabled = enabled
        self.policy = policy
        self.feishu = feishu
    }

    /// 渠道是否具备启动条件（已启用且凭据完整）
    public var isReadyToConnect: Bool {
        guard enabled else { return false }
        switch kind {
        case .feishu:
            return feishu?.isConfigured == true
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try c.decode(IMChannelKind.self, forKey: .kind)
        self.kind = kind
        self.id = try c.decodeIfPresent(String.self, forKey: .id) ?? kind.rawValue
        self.enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        self.policy = try c.decodeIfPresent(IMChannelPolicy.self, forKey: .policy) ?? IMChannelPolicy()
        self.feishu = try c.decodeIfPresent(FeishuChannelConfig.self, forKey: .feishu)
    }
}

/// IM 会话形态（单聊 / 群聊）
public enum IMChatType: String, Codable, Equatable, Hashable, Sendable {
    case direct
    case group
}

/// 记录一条 DispatchTask 的 IM 来源，用于回复回传与桌面端来源标注
public struct IMMessageSource: Codable, Equatable, Hashable, Sendable {
    public let channelId: String
    public let channelKind: IMChannelKind
    public let chatId: String
    public let messageId: String
    public let chatType: IMChatType
    public let senderName: String?
    /// 是否在桌面端对话流中展示该条 IM 对话（由收到消息时的渠道策略决定）
    public let showInDesktopTranscript: Bool

    public init(
        channelId: String,
        channelKind: IMChannelKind,
        chatId: String,
        messageId: String,
        chatType: IMChatType,
        senderName: String? = nil,
        showInDesktopTranscript: Bool = true
    ) {
        self.channelId = channelId
        self.channelKind = channelKind
        self.chatId = chatId
        self.messageId = messageId
        self.chatType = chatType
        self.senderName = senderName
        self.showInDesktopTranscript = showInDesktopTranscript
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        channelId = try c.decode(String.self, forKey: .channelId)
        channelKind = try c.decode(IMChannelKind.self, forKey: .channelKind)
        chatId = try c.decode(String.self, forKey: .chatId)
        messageId = try c.decode(String.self, forKey: .messageId)
        chatType = try c.decode(IMChatType.self, forKey: .chatType)
        senderName = try c.decodeIfPresent(String.self, forKey: .senderName)
        showInDesktopTranscript = try c.decodeIfPresent(Bool.self, forKey: .showInDesktopTranscript) ?? true
    }
}
