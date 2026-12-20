import Foundation

/// 语音转文字提供商
public enum SpeechToTextProvider: String, Codable, CaseIterable, Identifiable, Sendable {
    /// DeepSeek 语音识别
    case deepseek
    /// Magpie 网关语音转写
    case magpie

    public var id: String { rawValue }
}

/// 服务端持久化的非敏感配置（远程访问、Bark 推送与语音转文字提供商，随 Protocol v10 同步）
public struct ServerSettings: Codable, Equatable, Sendable {
    /// 远程访问：打开后 server 托管独立 Tailscale 节点，手机经 tailnet 连接（访问控制交给 tailnet ACL）
    public var enableRemoteAccess: Bool
    /// Bark iOS 推送开关（默认关闭）
    public var barkPushEnabled: Bool
    /// 语音转文字提供商（默认 DeepSeek）
    public var speechToTextProvider: SpeechToTextProvider
    /// DeepSeek 提供商的 Base URL 覆盖（留空使用默认地址）
    public var speechToTextDeepSeekBaseURL: String
    /// Magpie 提供商的 Base URL 覆盖（留空使用默认地址）
    public var speechToTextMagpieBaseURL: String

    public init(
        enableRemoteAccess: Bool = false,
        barkPushEnabled: Bool = false,
        speechToTextProvider: SpeechToTextProvider = .deepseek,
        speechToTextDeepSeekBaseURL: String = "",
        speechToTextMagpieBaseURL: String = ""
    ) {
        self.enableRemoteAccess = enableRemoteAccess
        self.barkPushEnabled = barkPushEnabled
        self.speechToTextProvider = speechToTextProvider
        self.speechToTextDeepSeekBaseURL = speechToTextDeepSeekBaseURL
        self.speechToTextMagpieBaseURL = speechToTextMagpieBaseURL
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enableRemoteAccess = try c.decodeIfPresent(Bool.self, forKey: .enableRemoteAccess) ?? false
        barkPushEnabled = try c.decodeIfPresent(Bool.self, forKey: .barkPushEnabled) ?? false
        let rawProvider = try c.decodeIfPresent(String.self, forKey: .speechToTextProvider)
        speechToTextProvider = rawProvider.flatMap(SpeechToTextProvider.init(rawValue:)) ?? .deepseek
        speechToTextDeepSeekBaseURL = try c.decodeIfPresent(String.self, forKey: .speechToTextDeepSeekBaseURL) ?? ""
        speechToTextMagpieBaseURL = try c.decodeIfPresent(String.self, forKey: .speechToTextMagpieBaseURL) ?? ""
    }
}
