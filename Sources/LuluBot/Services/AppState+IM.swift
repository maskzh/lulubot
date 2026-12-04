import Foundation
import LuluBotCore
import LuluBotIM

// MARK: - IM 渠道配置与连接状态

extension AppState {
    /// 查询指定 Bot 某 IM 渠道的实时连接状态
    func imConnectionState(for botId: String, channelId: String) -> IMConnectionState {
        imStatuses[IMChannelKey(botId: botId, channelId: channelId)] ?? .disconnected
    }

    func updateIMChannel(_ config: IMChannelConfig, for bot: Bot) { engine.updateIMChannel(config, for: bot) }
    func removeIMChannel(id channelId: String, for bot: Bot) { engine.removeIMChannel(id: channelId, for: bot) }

    func testIMConnection(_ config: IMChannelConfig) async throws -> IMTestResult {
        try await engine.testIMConnection(config)
    }
}
