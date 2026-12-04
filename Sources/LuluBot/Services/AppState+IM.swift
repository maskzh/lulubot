import Foundation
import LuluBotCore
import LuluBotIM
import LuluBotKit

// MARK: - IM 渠道配置与连接状态

extension AppState {
    /// 查询指定 Bot 某 IM 渠道的实时连接状态
    func imConnectionState(for botId: String, channelId: String) -> IMConnectionState {
        imStatuses[IMChannelKey(botId: botId, channelId: channelId)] ?? .disconnected
    }

    func updateIMChannel(_ config: IMChannelConfig, for bot: Bot) { send(.updateIMChannel(config, bot: bot)) }
    func removeIMChannel(id channelId: String, for bot: Bot) { send(.removeIMChannel(id: channelId, bot: bot)) }

    func testIMConnection(_ config: IMChannelConfig) async throws -> IMTestResult {
        guard case .imTest(let result) = try await client.request(.testIMConnection(config)) else {
            throw EngineClient.ClientError.failure(L("测试结果无效", "Invalid test result"))
        }
        return result
    }
}
