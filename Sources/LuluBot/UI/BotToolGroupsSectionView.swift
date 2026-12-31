import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// Bot 详情 Sheet 中的「内置能力」折叠区：默认折叠只占一行，展开后按 Bot 单独开关可选 MCP 工具组
struct BotToolGroupsSectionView: View {
    let bot: Bot
    let connection: MacConnection
    @Bindable var state: AppState

    @State private var isExpanded = false

    var body: some View {
        BotToolGroupsDisclosureView(
            bot: bot,
            isExpanded: $isExpanded,
            availableGroups: BotToolGroup.availableGroups(
                magpieEnabled: connection.session.mirror.serverSettings.magpieEnabled
            )
        ) { group, enabled in
            state.updateBot(bot.togglingToolGroup(group, enabled: enabled), on: connection)
        }
        .onChange(of: bot.id) { _, _ in
            isExpanded = false
        }
    }
}
