import Foundation
import LuluBotCore
import LuluBotKit

// MARK: - IM 渠道配置与连接状态

extension AppState {
    /// 查询指定 Bot 某 IM 渠道的实时连接状态
    func imConnectionState(for botId: String, channelId: String, on connection: MacConnection? = nil) -> IMConnectionState {
        let target = connection ?? localConnection
        return target.session.mirror.imStatuses[IMChannelKey(botId: botId, channelId: channelId)] ?? .disconnected
    }

    func updateIMChannel(_ config: IMChannelConfig, for bot: Bot, on connection: MacConnection? = nil) {
        send(.updateIMChannel(config, bot: bot), on: connection)
    }

    func removeIMChannel(id channelId: String, for bot: Bot, on connection: MacConnection? = nil) {
        send(.removeIMChannel(id: channelId, bot: bot), on: connection)
    }

    func testIMConnection(_ config: IMChannelConfig, on connection: MacConnection? = nil) async throws -> IMTestResult {
        let target = connection ?? localConnection
        guard case .imTest(let result) = try await target.session.request(.testIMConnection(config)) else {
            throw EngineClient.ClientError.failure(L("测试结果无效", "Invalid test result"))
        }
        return result
    }
}
