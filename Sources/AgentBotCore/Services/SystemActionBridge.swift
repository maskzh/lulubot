import Foundation

/// agentbot-mcp 与 AgentBot.app 之间的本地 Mac 系统能力桥接协议：
/// 所有涉及 macOS TCC 权限（日历 / 提醒事项 / 通知 / AppleEvents / 剪贴板 / 打开应用）的操作均路由到
/// 已签名的 AgentBot.app 主进程执行，避免子进程 CLI 拿不到 TCC 授权或无法弹窗。
public struct SystemActionRequest: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let action: String
    public let arguments: [String: String]
    public let botId: String?
    public let botName: String?
    public let createdAt: Date

    public init(
        id: String = UUID().uuidString.lowercased(),
        action: String,
        arguments: [String: String] = [:],
        botId: String? = nil,
        botName: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.action = action
        self.arguments = arguments
        self.botId = botId
        self.botName = botName
        self.createdAt = createdAt
    }
}

public struct SystemActionResponse: Codable, Equatable, Sendable {
    public let id: String
    public let ok: Bool
    public let output: String

    public init(id: String, ok: Bool, output: String) {
        self.id = id
        self.ok = ok
        self.output = output
    }
}

/// 基于 `~/.agentbot/bridge/` + `DistributedNotificationCenter` 的轻量跨进程请求/响应通道
public struct SystemActionBridge: Sendable {
    public static let requestNotificationName = "com.maskzh.AgentBot.systemActionRequest"
    public static let defaultTimeout: Duration = .seconds(60)
    public static let pollInterval: Duration = .milliseconds(50)

    public let bridgeDirURL: URL

    public init(store: BotStore = BotStore()) {
        self.bridgeDirURL = store.rootURL.appendingPathComponent("bridge", isDirectory: true)
    }

    public init(bridgeDirURL: URL) {
        self.bridgeDirURL = bridgeDirURL
    }

    private func requestFileURL(id: String) -> URL {
        bridgeDirURL.appendingPathComponent("req-\(id).json")
    }

    private func responseFileURL(id: String) -> URL {
        bridgeDirURL.appendingPathComponent("res-\(id).json")
    }

    /// MCP 侧调用：投递系统能力请求并等待 AgentBot.app 执行返回结果
    public func invoke(
        action: String,
        arguments: [String: String] = [:],
        bot: Bot? = nil,
        timeout: Duration = Self.defaultTimeout
    ) async throws -> String {
        let fm = FileManager.default
        try fm.createDirectory(at: bridgeDirURL, withIntermediateDirectories: true)

        let request = SystemActionRequest(
            action: action,
            arguments: arguments,
            botId: bot?.id,
            botName: bot?.name
        )
        let reqURL = requestFileURL(id: request.id)
        let resURL = responseFileURL(id: request.id)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(request)
        try data.write(to: reqURL, options: .atomic)

        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name(Self.requestNotificationName),
            object: request.id,
            userInfo: nil,
            deliverImmediately: true
        )

        defer {
            try? fm.removeItem(at: reqURL)
            try? fm.removeItem(at: resURL)
        }

        let decoder = JSONDecoder()
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if let resData = try? Data(contentsOf: resURL),
               let response = try? decoder.decode(SystemActionResponse.self, from: resData) {
                if response.ok {
                    return response.output
                }
                throw BridgeError.executionFailed(response.output)
            }
            try await Task.sleep(for: Self.pollInterval)
        }
        throw BridgeError.appUnavailable
    }

    /// App 侧调用：拉取待处理的请求列表（读取后立即删除请求文件，防止重复执行）
    public func consumePendingRequests() -> [SystemActionRequest] {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: bridgeDirURL, includingPropertiesForKeys: nil) else {
            return []
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        var requests: [SystemActionRequest] = []
        for url in files where url.lastPathComponent.hasPrefix("req-") && url.pathExtension == "json" {
            guard let data = try? Data(contentsOf: url),
                  let req = try? decoder.decode(SystemActionRequest.self, from: data) else { continue }
            try? fm.removeItem(at: url)
            // 丢弃超过 60 秒的陈旧请求
            if Date().timeIntervalSince(req.createdAt) < 60 {
                requests.append(req)
            }
        }
        return requests.sorted { $0.createdAt < $1.createdAt }
    }

    /// App 侧调用：写入执行结果给等待中的 MCP
    public func writeResponse(_ response: SystemActionResponse) {
        let fm = FileManager.default
        try? fm.createDirectory(at: bridgeDirURL, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        if let data = try? encoder.encode(response) {
            try? data.write(to: responseFileURL(id: response.id), options: .atomic)
        }
    }

    public enum BridgeError: LocalizedError {
        case appUnavailable
        case executionFailed(String)

        public var errorDescription: String? {
            switch self {
            case .appUnavailable:
                return "AgentBot 主应用未响应，请确认 AgentBot 已打开并在菜单栏运行。"
            case .executionFailed(let message):
                return message
            }
        }
    }
}
