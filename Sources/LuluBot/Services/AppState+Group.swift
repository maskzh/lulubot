import Foundation
import LuluBotClient
import LuluBotCore
import LuluBotKit

// MARK: - 群聊：创建、发言、投递与收尾

extension AppState {
    var selectedGroup: BotGroup? {
        groups.first { $0.id == selectedGroupId }
    }

    /// 主窗口当前的对话对象（打开群聊时为群，否则为选中的 Bot）
    var selectedTarget: ChatTarget? {
        selectedGroup.map(ChatTarget.group) ?? selectedBot.map(ChatTarget.bot)
    }

    /// 按会话 id 找对话对象（Bot 或群）
    func target(for id: String) -> ChatTarget? {
        session.mirror.target(for: id)
    }

    /// 对话里的 Bot：单聊是它自己，群聊是群成员（已删除的 Bot 跳过）
    func members(of target: ChatTarget) -> [Bot] { session.mirror.members(of: target) }

    /// 群里正在处理的成员及其最早的进行中任务开始时间（按开始先后）
    func busyMembers(of group: BotGroup) -> [(bot: Bot, startedAt: Date)] {
        session.mirror.busyMembers(of: group)
    }

    /// 侧栏会话：Bot 与群聊混排（置顶在前，按拖拽保存的顺序）
    var railTargets: [ChatTarget] {
        BotStore.railOrder(bots: bots, groups: groups, saved: railOrder).compactMap(target(for:))
    }

    func isPinned(_ target: ChatTarget) -> Bool { session.mirror.isPinned(target.id) }

    /// 置顶 / 取消置顶（逻辑与 iOS 共用 `EngineMirror.togglePin`）
    func togglePin(_ target: ChatTarget) {
        if let request = session.mirror.togglePin(target.id) { send(request) }
    }

    /// 拖动换位：拖过其他会话时实时换位，拖进另一分区即随之置顶或取消置顶
    func moveRail(_ id: String, onto target: ChatTarget) {
        if let request = session.mirror.moveRail(id, onto: target.id) { send(request) }
    }

    func selectGroup(_ group: BotGroup) {
        guard selectedGroupId != group.id else { return }
        selectedGroupId = group.id
        notifications.clearNotifications(for: group.id)
        statusBanner = nil
        panelFocusRevision += 1
    }

    func createGroup(name: String, memberIds: [String]) {
        Task { @MainActor in
            do {
                if case .group(let group) = try await client.request(.createGroup(name: name, memberIds: memberIds)) {
                    selectGroup(group)
                }
            } catch {
                statusBanner = L("创建失败：\(error.localizedDescription)", "Failed to create: \(error.localizedDescription)")
            }
        }
    }

    func deleteGroup(_ group: BotGroup) { send(.deleteGroup(group)) }
    func renameGroup(_ group: BotGroup, to name: String) { send(.renameGroup(group, name: name)) }
    func removeMember(_ bot: Bot, from group: BotGroup) { send(.removeMember(bot, group: group)) }

    /// 发送群输入框里的草稿（内联标签、附件、截图与单聊一致，@ 成员即点名）
    func dispatchGroupDraft(_ group: BotGroup) {
        Task { @MainActor in
            do {
                try await session.sendDraft(to: .group(group))
            } catch {
                statusBanner = L("发送失败：\(error.localizedDescription)", "Send failed: \(error.localizedDescription)")
            }
        }
    }
}
