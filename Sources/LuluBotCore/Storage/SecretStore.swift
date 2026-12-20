import Foundation

/// 支持的密钥名（白名单）：名字同时作为环境变量名与钥匙串 account
public enum SecretName {
    /// 语音识别（DeepSeek 提供商）API Key
    public static let deepseekAPIKey = "DEEPSEEK_API_KEY"
    /// 语音识别（Magpie 提供商）可选 API Key
    public static let magpieAPIKey = "MAGPIE_API_KEY"
    /// Bark 推送地址
    public static let barkPushURL = "BARK_PUSH_URL"
    /// Bark AES-CBC 加密密钥
    public static let barkEncryptionKey = "BARK_ENCRYPTION_KEY"

    /// 允许客户端读写的全部密钥名
    public static let allowed: Set<String> = [deepseekAPIKey, magpieAPIKey, barkPushURL, barkEncryptionKey]
}

/// 密钥来源（环境变量优先于持久化存储）
public enum SecretSource: String, Codable, Equatable, Sendable {
    case environment = "env"
    case keychain
}

/// 密钥状态：只有是否已配置与来源，永不包含明文
public struct SecretStatus: Codable, Equatable, Sendable {
    public let isConfigured: Bool
    /// 已配置时的来源；未配置为 nil
    public let source: SecretSource?

    public init(isConfigured: Bool, source: SecretSource?) {
        self.isConfigured = isConfigured
        self.source = source
    }

    /// 未配置
    public static let notConfigured = SecretStatus(isConfigured: false, source: nil)
}
