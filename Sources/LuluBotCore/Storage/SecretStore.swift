import Foundation

/// 支持的密钥名（白名单）：名字同时作为环境变量名与钥匙串 account
public enum SecretName {
    /// 语音识别（DeepSeek）API Key
    public static let deepseekAPIKey = "DEEPSEEK_API_KEY"

    /// 允许客户端读写的全部密钥名
    public static let allowed: Set<String> = [deepseekAPIKey]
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

/// 密钥操作错误（不含密钥内容）
public enum SecretError: LocalizedError, Equatable {
    /// 名字不在 `SecretName.allowed` 白名单里
    case unsupportedName(String)
    /// 当前平台没有可用的密钥存储
    case storageUnavailable

    public var errorDescription: String? {
        switch self {
        case .unsupportedName(let name):
            return L("不支持的密钥名：\(name)", "Unsupported secret name: \(name)")
        case .storageUnavailable:
            return L("当前平台不支持保存密钥，请改用环境变量", "Saving secrets isn't supported on this platform; use an environment variable instead")
        }
    }
}

/// 按名字存取敏感值的持久化存储；环境变量覆盖由 `Secrets` 处理
public protocol SecretStore: Sendable {
    /// 读取存储里的原始值（不含环境变量覆盖；未存过为 nil）
    func storedValue(named name: String) throws -> String?
    /// 写入或清除（nil 为清除）存储值
    func storeValue(_ value: String?, named name: String) throws
}

/// 密钥门面：环境变量优先于 `SecretStore`，对外只给出值或状态，明文不参与日志
public struct Secrets: Sendable {
    public let store: any SecretStore
    /// 环境变量快照（名字即环境变量名）
    public let environment: [String: String]

    public init(store: any SecretStore, environment: [String: String]) {
        self.store = store
        self.environment = environment
    }

    /// 有效值：环境变量优先，其次存储；都为空返回 nil
    public func value(named name: String) -> String? {
        guard SecretName.allowed.contains(name) else { return nil }
        if let fromEnv = environment[name]?.trimmingCharacters(in: .whitespacesAndNewlines), !fromEnv.isEmpty {
            return fromEnv
        }
        guard let raw = try? store.storedValue(named: name) else { return nil }
        let fromStore = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return fromStore.isEmpty ? nil : fromStore
    }

    /// 状态：只说明是否已配置与来源
    public func status(named name: String) -> SecretStatus {
        guard SecretName.allowed.contains(name) else { return .notConfigured }
        if let fromEnv = environment[name]?.trimmingCharacters(in: .whitespacesAndNewlines), !fromEnv.isEmpty {
            return SecretStatus(isConfigured: true, source: .environment)
        }
        guard let raw = try? store.storedValue(named: name) else { return .notConfigured }
        let fromStore = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return fromStore.isEmpty ? .notConfigured : SecretStatus(isConfigured: true, source: .keychain)
    }

    /// 写入或清除存储值（去掉首尾空白；nil 或空白串即清除），环境变量不受影响
    public func set(_ value: String?, named name: String) throws {
        guard SecretName.allowed.contains(name) else { throw SecretError.unsupportedName(name) }
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        try store.storeValue(trimmed.isEmpty ? nil : trimmed, named: name)
    }
}

/// 内存实现（单测用，不接触系统钥匙串）
public final class InMemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String]

    public init(_ values: [String: String] = [:]) {
        self.values = values
    }

    public func storedValue(named name: String) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        return values[name]
    }

    public func storeValue(_ value: String?, named name: String) throws {
        lock.lock()
        defer { lock.unlock() }
        if let value, !value.isEmpty {
            values[name] = value
        } else {
            values.removeValue(forKey: name)
        }
    }
}
