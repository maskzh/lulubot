import LuluBotClient
import LuluBotCore

/// 项目新建会话时的成员选择菜单（Mac 与 iOS 共用）：
/// 单成员无需弹菜单直接开草稿，多成员列出全部成员（沿用项目成员既有排序，Lead 在首位并带副标题、金星与分隔线）
@MainActor
public enum ProjectNewThreadMenu {
    /// 仅有一个成员时直接返回该成员（零额外点击）；多成员或空返回 nil
    public static func directBot(for members: [ProjectMember]) -> Bot? {
        members.count == 1 ? members[0].bot : nil
    }

    /// 成员菜单元素：Lead 带系统副标题、金黄色星标并与普通成员之间加分隔线；普通成员只显示名称
    public static func elements(
        members: [ProjectMember],
        onSelect: @escaping @MainActor (Bot) -> Void
    ) -> [MenuElement] {
        var result: [MenuElement] = []
        for (index, member) in members.enumerated() {
            if member.role == .lead {
                result.append(.action(
                    title: member.bot.name,
                    subtitle: L("负责人", "Lead"),
                    icon: .systemImage("star.fill", tint: .leadGold)
                ) {
                    onSelect(member.bot)
                })
                // Lead 与后续普通成员之间加分隔线
                if index < members.count - 1 {
                    result.append(.separator)
                }
            } else {
                result.append(.action(title: member.bot.name) {
                    onSelect(member.bot)
                })
            }
        }
        return result
    }

    /// 完整菜单模型（供原生菜单弹出 / 工具栏菜单使用）
    public static func model(
        members: [ProjectMember],
        onSelect: @escaping @MainActor (Bot) -> Void
    ) -> MenuModel {
        MenuModel(elements: elements(members: members, onSelect: onSelect))
    }
}
