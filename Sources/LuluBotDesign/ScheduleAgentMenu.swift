import LuluBotCore
import SwiftUI

/// 定时任务后台会话的 Agent 切换入口（Mac 与 iOS 共用）：显示当前生效 Agent 的图标，点开原生菜单选择「跟随主会话」或其他 Agent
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
        let icon: MenuIcon = if let agent = agents.first(where: { $0.id == effectiveId }) {
            .assetImage(AgentBrandIcon.imageName(for: agent))
        } else {
            .systemImage("cpu")
        }
        NativeMenuButton(
            icon: icon,
            iconSize: Self.iconSize,
            accessibilityLabel: L("后台会话 Agent", "Background Agent"),
            help: L("后台定时任务使用的 Agent（不提供定时任务、交互卡片、Bot 协作与子代理工具）", "Agent for background scheduled tasks (no schedule, card, collaboration, or subagent tools)"),
            menu: menu
        )
        .fixedSize()
    }

    /// 菜单在打开前按当前 bot 状态构建：勾选项与点击动作同原来 SwiftUI `Menu` 一致
    private func menu() -> MenuModel {
        let mainName = agents.first { $0.id == bot.agentId }?.name ?? bot.agentId
        var elements: [MenuElement] = [
            .action(
                title: L("跟随主会话（\(mainName)）", "Same as Chat (\(mainName))"),
                isChecked: bot.scheduleAgentId == nil
            ) {
                onSelect(nil)
            },
            .separator
        ]
        for agent in agents {
            elements.append(.action(
                title: agent.name,
                icon: .assetImage(AgentBrandIcon.imageName(for: agent)),
                isChecked: bot.scheduleAgentId == agent.id
            ) {
                onSelect(agent.id)
            })
        }
        return MenuModel(elements: elements)
    }
}
