import Foundation
import LuluBotCore

/// Bot 与其 IM 渠道的联合键
public struct IMChannelKey: Codable, Hashable, Sendable {
    public let botId: String
    public let channelId: String

    public init(botId: String, channelId: String) {
        self.botId = botId
        self.channelId = channelId
    }
}

/// 驱动工厂：将渠道配置实例化为对应的平台驱动，并支持凭据连通性测试
public protocol IMDriverFactory: Sendable {
    func makeDriver(botId: String, config: IMChannelConfig) throws -> any IMChannelDriver
    func testConnection(config: IMChannelConfig) async throws -> IMTestResult
}

/// 默认驱动工厂（当前内置飞书，后续新增平台仅需在此注册分支）
public struct DefaultIMDriverFactory: IMDriverFactory {
    public init() {}

    public func makeDriver(botId: String, config: IMChannelConfig) throws -> any IMChannelDriver {
        switch config.kind {
        case .feishu:
            guard let feishu = config.feishu, feishu.isConfigured else {
                throw IMChannelError.invalidConfiguration(L("请填写 App ID 和 App Secret", "App ID and App Secret are required"))
            }
            return FeishuChannelDriver(channelId: config.id, config: feishu, policy: config.policy)
        }
    }

    public func testConnection(config: IMChannelConfig) async throws -> IMTestResult {
        switch config.kind {
        case .feishu:
            guard let feishu = config.feishu, feishu.isConfigured else {
                throw IMChannelError.invalidConfiguration(L("请填写 App ID 和 App Secret", "App ID and App Secret are required"))
            }
            let api = FeishuAPIClient(config: feishu)
            let info = try await api.fetchBotInfo()
            let display = info.appName.isEmpty ? feishu.appId : info.appName
            return IMTestResult(
                botDisplayName: display,
                detail: L("连接成功：\(display)", "Connected: \(display)")
            )
        }
    }
}

/// IM 渠道统一管理器：按 Bot 生命周期自动启停各渠道驱动、去重入站消息、路由出站回复
public actor IMChannelManager {
    private struct ActiveChannel {
        let config: IMChannelConfig
        let driver: any IMChannelDriver
    }

    private let factory: any IMDriverFactory
    private var activeChannels: [IMChannelKey: ActiveChannel] = [:]
    private var states: [IMChannelKey: IMConnectionState] = [:]
    private var deduplicator = IMMessageDeduplicator()

    private var onStateChange: (@Sendable (IMChannelKey, IMConnectionState) -> Void)?
    private var onIncomingMessage: (@Sendable (String, IMIncomingMessage) -> Void)?
    private var onCardAction: (@Sendable (String, IMCardActionEvent) async -> IMCardActionResponse?)?

    public init(factory: any IMDriverFactory = DefaultIMDriverFactory()) {
        self.factory = factory
    }

    /// 注册全局回调（在 AppState 初始化时绑定）
    public func configureHandlers(
        onStateChange: @escaping @Sendable (IMChannelKey, IMConnectionState) -> Void,
        onIncomingMessage: @escaping @Sendable (String, IMIncomingMessage) -> Void,
        onCardAction: (@Sendable (String, IMCardActionEvent) async -> IMCardActionResponse?)? = nil
    ) {
        self.onStateChange = onStateChange
        self.onIncomingMessage = onIncomingMessage
        self.onCardAction = onCardAction
    }

    /// 按当前所有 Bot 的配置全量对齐渠道运行态：新增/变更重启、禁用/删除停止、无变化保持不断线
    public func sync(bots: [Bot]) async {
        var desired: [IMChannelKey: IMChannelConfig] = [:]
        for bot in bots {
            for channel in bot.imChannels where channel.isReadyToConnect {
                desired[IMChannelKey(botId: bot.id, channelId: channel.id)] = channel
            }
        }

        // 停掉已删除、已禁用或配置发生变更的渠道
        for (key, existing) in activeChannels {
            if desired[key] != existing.config {
                await existing.driver.stop()
                activeChannels.removeValue(forKey: key)
                if desired[key] == nil {
                    updateState(.disconnected, for: key)
                }
            }
        }

        // 启动新增或变更后的渠道
        for (key, config) in desired where activeChannels[key] == nil {
            do {
                let driver = try factory.makeDriver(botId: key.botId, config: config)
                activeChannels[key] = ActiveChannel(config: config, driver: driver)
                updateState(.connecting, for: key)
                await driver.start(
                    onEvent: { [weak self] event in
                        guard let self else { return }
                        Task { await self.handleDriverEvent(event, for: key) }
                    },
                    onCardAction: { [weak self] action in
                        guard let self else { return nil }
                        return await self.handleCardAction(action, for: key)
                    }
                )
            } catch {
                updateState(.failed(error.localizedDescription), for: key)
            }
        }
    }

    /// 测试单条 IM 配置的凭据与连通性（不改变正在运行的连接）
    public func testConnection(config: IMChannelConfig) async throws -> IMTestResult {
        try await factory.testConnection(config: config)
    }

    /// 将 Bot 的回复回传到触发该任务的 IM 会话
    public func sendReply(botId: String, source: IMMessageSource, markdown: String) async throws {
        let key = IMChannelKey(botId: botId, channelId: source.channelId)
        guard let active = activeChannels[key] else {
            throw IMChannelError.driverNotConnected(botId: botId, channelId: source.channelId)
        }
        try await active.driver.sendReply(
            IMOutgoingMessage(markdown: markdown),
            to: IMReplyTarget(source: source)
        )
    }

    /// 回复已并进卡片、不再单独发文字时，收尾该会话的「处理中」提示
    public func finishReply(botId: String, source: IMMessageSource) async {
        await activeChannels[IMChannelKey(botId: botId, channelId: source.channelId)]?.driver.finishReply(to: IMReplyTarget(source: source))
    }

    /// 将 A2UI 卡片发送到对应 IM 会话，返回平台卡片消息 ID
    public func sendCard(botId: String, source: IMMessageSource, surface: BotSurface) async throws -> String {
        let key = IMChannelKey(botId: botId, channelId: source.channelId)
        guard let active = activeChannels[key] else {
            throw IMChannelError.driverNotConnected(botId: botId, channelId: source.channelId)
        }
        return try await active.driver.sendCard(surface, to: IMReplyTarget(source: source))
    }

    /// 原地更新已发送的 IM 交互卡片
    public func updateCard(botId: String, channelId: String, messageId: String, surface: BotSurface) async throws {
        let key = IMChannelKey(botId: botId, channelId: channelId)
        guard let active = activeChannels[key] else {
            throw IMChannelError.driverNotConnected(botId: botId, channelId: channelId)
        }
        try await active.driver.updateCard(messageId: messageId, surface: surface)
    }

    /// 查询所有渠道当前连接状态快照
    public func allStates() -> [IMChannelKey: IMConnectionState] {
        states
    }

    /// 查询单个渠道当前连接状态
    public func state(for key: IMChannelKey) -> IMConnectionState {
        states[key] ?? .disconnected
    }

    /// 停止全部 IM 连接（彻底退出应用时调用）
    public func stopAll() async {
        let channels = activeChannels
        activeChannels.removeAll()
        for (key, active) in channels {
            await active.driver.stop()
            updateState(.disconnected, for: key)
        }
    }

    private func handleDriverEvent(_ event: IMDriverEvent, for key: IMChannelKey) {
        // 忽略已经停掉或替换掉的旧驱动回调
        guard activeChannels[key] != nil else { return }
        switch event {
        case .stateChanged(let state):
            updateState(state, for: key)
        case .messageReceived(let message):
            let dedupKey = "\(key.botId):\(message.channelId):\(message.messageId)"
            guard deduplicator.insertIfNew(dedupKey) else { return }
            onIncomingMessage?(key.botId, message)
        }
    }

    private func handleCardAction(_ action: IMCardActionEvent, for key: IMChannelKey) async -> IMCardActionResponse? {
        guard activeChannels[key] != nil else { return nil }
        return await onCardAction?(key.botId, action)
    }

    private func updateState(_ state: IMConnectionState, for key: IMChannelKey) {
        guard states[key] != state else { return }
        states[key] = state
        onStateChange?(key, state)
    }
}
