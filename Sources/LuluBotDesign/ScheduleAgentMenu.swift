import LuluBotCore
import SwiftUI

/// 定时任务后台会话的 Agent 切换入口（Mac 与 iOS 共用）：显示当前生效 Agent 的图标，点开菜单选择「跟随主会话」或其他 Agent
public struct ScheduleAgentMenu: View {
    private let bot: Bot
    private let agents: [ExternalAgent]
    private let onSelect: (String?) -> Void

    /// 图标边长：与分组标题文字等高
    private static var iconSize: CGFloat { DS.Spacing.xl }

    /// - agents：可选的 Agent（已安装的）；onSelect 传 nil 表示跟随主会话
    public init(bot: Bot, agents: [ExternalAgent], onSelect: @escaping (String?) -> Void) {
        self.bot = bot
        self.agents = agents
        self.onSelect = onSelect
    }

    public var body: some View {
        let effectiveId = bot.scheduleAgentId ?? bot.agentId
        let mainName = agents.first { $0.id == bot.agentId }?.name ?? bot.agentId
        Menu {
            Toggle(isOn: Binding(get: { bot.scheduleAgentId == nil }, set: { if $0 { onSelect(nil) } })) {
                Text(L("跟随主会话（\(mainName)）", "Same as Chat (\(mainName))"))
            }
            Divider()
            ForEach(agents) { agent in
                Toggle(isOn: Binding(get: { bot.scheduleAgentId == agent.id }, set: { if $0 { onSelect(agent.id) } })) {
                    Label { Text(agent.name) } icon: { Image(AgentBrandIcon.imageName(for: agent)) }
                }
            }
        } label: {
            if let agent = agents.first(where: { $0.id == effectiveId }) {
                AgentBrandIcon(agent: agent, size: Self.iconSize)
            } else {
                Image(systemName: "cpu")
            }
        }
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .fixedSize()
        .help(L("后台定时任务使用的 Agent（只提供核心通信工具）", "Agent for background scheduled tasks (core messaging tools only)"))
        .accessibilityLabel(L("后台会话 Agent", "Background Agent"))
    }
}
