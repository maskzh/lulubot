import Foundation

/// Bot 与其 IM 渠道的联合键
public struct IMChannelKey: Codable, Hashable, Sendable {
    public let botId: String
    public let channelId: String

    public init(botId: String, channelId: String) {
        self.botId = botId
        self.channelId = channelId
    }
}

/// 单个 IM 渠道的连接运行态
public enum IMConnectionState: Codable, Equatable, Sendable {
    case disconnected
    case connecting
    case connected(botDisplayName: String?)
    case failed(String)

    private enum CodingKeys: String, CodingKey {
        case state
        case botDisplayName
        case message
    }

    /// 连接态标识：未连接
    private static let disconnectedState = "disconnected"
    /// 连接态标识：连接中
    private static let connectingState = "connecting"
    /// 连接态标识：已连接
    private static let connectedState = "connected"
    /// 连接态标识：连接失败
    private static let failedState = "failed"

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let state = try c.decode(String.self, forKey: .state)
        switch state {
        case Self.disconnectedState:
            self = .disconnected
        case Self.connectingState:
            self = .connecting
        case Self.connectedState:
            self = .connected(botDisplayName: try c.decodeIfPresent(String.self, forKey: .botDisplayName))
        case Self.failedState:
            self = .failed(try c.decodeIfPresent(String.self, forKey: .message) ?? "")
        default:
            self = .disconnected
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .disconnected:
            try c.encode(Self.disconnectedState, forKey: .state)
        case .connecting:
            try c.encode(Self.connectingState, forKey: .state)
        case .connected(let botDisplayName):
            try c.encode(Self.connectedState, forKey: .state)
            try c.encodeIfPresent(botDisplayName, forKey: .botDisplayName)
        case .failed(let message):
            try c.encode(Self.failedState, forKey: .state)
            try c.encode(message, forKey: .message)
        }
    }

    public var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    public var localizedTitle: String {
        switch self {
        case .disconnected: return L("未连接", "Disconnected")
        case .connecting: return L("连接中…", "Connecting…")
        case .connected: return L("已连接", "Connected")
        case .failed: return L("连接失败", "Connection Failed")
        }
    }

    public var errorMessage: String? {
        if case .failed(let message) = self { return message }
        return nil
    }
}

/// 凭据连通性测试结果
public struct IMTestResult: Codable, Equatable, Sendable {
    public let botDisplayName: String?
    public let detail: String

    public init(botDisplayName: String? = nil, detail: String) {
        self.botDisplayName = botDisplayName
        self.detail = detail
    }
}
