import Foundation
import LuluBotCore
import LuluBotKit

// MARK: - 群聊与侧栏顺序

extension BotEngine {
    var groupChat: GroupChat { GroupChat(store: store) }

    func reloadGroupsFromStore() {
        let nextGroups = store.loadGroups()
        let nextOrder = store.loadRailOrder()
        if railOrder != nextOrder { railOrder = nextOrder }
        if groups != nextGroups { groups = nextGroups }
    }

    /// 按给定的侧栏顺序与置顶集合重排（拖拽时实时调用：先改内存再落盘，不整体重载）
    public func arrangeRail(_ arranged: [String], pinned: Set<String>) {
        let rank = Dictionary(arranged.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        railOrder = arranged
        bots = bots.map { bot in
            var updated = bot
            updated.isPinned = pinned.contains(bot.id)
            return updated
        }
        .sorted { (rank[$0.id] ?? .max) < (rank[$1.id] ?? .max) }
        groups = groups.map { group in
            var updated = group
            updated.isPinned = pinned.contains(group.id)
            return updated
        }
        try? store.arrangeConversations(order: arranged, pinned: pinned)
    }

    public func createGroup(name: String, memberIds: [String]) throws -> BotGroup {
        let group = try groupChat.createGroup(name: name, memberIds: memberIds)
        reloadGroupsFromStore()
        initializeReadCursor(for: group.id)
        return group
    }

    /// 删除群：进行中的群任务先停下，再连同全部群消息删除
    public func deleteGroup(_ group: BotGroup) {
        for task in tasks where task.groupId == group.id && task.status.isPending {
            cancelTask(task)
        }
        for bot in members(of: group) {
            stopGroupSessions(of: bot) { $0 == group.id }
        }
        try? store.deleteGroup(id: group.id)
        readCursors.removeValue(forKey: group.id)
        reloadTasksFromStore()
        reloadGroupsFromStore()
    }

    public func renameGroup(_ group: BotGroup, to name: String) {
        _ = try? store.updateGroup(id: group.id) { $0.name = name }
        reloadGroupsFromStore()
    }

    /// 移出成员（不少于成员下限）
    public func removeMember(_ bot: Bot, from group: BotGroup) {
        guard group.memberIds.count > BotGroup.minMembers else { return }
        _ = try? store.updateGroup(id: group.id) { latest in
            guard latest.memberIds.count > BotGroup.minMembers else { return }
            latest.memberIds.removeAll { $0 == bot.id }
            latest.seenIds.removeValue(forKey: bot.id)
        }
        stopGroupSessions(of: bot) { $0 == group.id }
        reloadGroupsFromStore()
    }

    /// 停掉 Bot 在指定群里的会话终端并忘掉记下的会话 id（删群、移出成员、删 Bot、换 Agent 时）
    func stopGroupSessions(of bot: Bot, where matches: (String) -> Bool) {
        let sessions = groups.map(\.id).filter(matches).map { bot.groupSession(groupId: $0, hasConversation: false) }
        guard !sessions.isEmpty else { return }
        let names = Set(sessions.map(\.herdrSessionName))
        try? store.removeAgentSessions { names.contains($0) }
        let runtime = runtime
        Task.detached {
            for session in sessions { runtime.stop(bot: session) }
        }
    }

    /// 用户在群里发言，并投递给被触发的成员
    public func postGroupMessage(groupId: String, prompt: String, segments: [MessageSegment]?, context: ContextEnvelope) throws {
        markConversationReadToLatest(groupId)
        try groupChat.postUserMessage(groupId: groupId, prompt: prompt, segments: segments, context: context)
        reloadTasksFromStore()
        reloadGroupsFromStore()
        deliverGroupMessages(groupId: groupId)
    }

    /// 把群里的新消息投递给被触发的成员（空闲成员开新任务，处理中的成员插话补充）
    func deliverGroupMessages(groupId: String) {
        do {
            let deliveries = try groupChat.prepareDeliveries(groupId: groupId)
            if deliveries.contains(where: { if case .followUp = $0 { true } else { false } }) {
                reloadTasksFromStore()
            }
            for delivery in deliveries {
                switch delivery {
                case .task(let task, let bot): deliver(task: task, to: bot)
                case .followUp(let followUp, let task, let bot): deliverFollowUp(followUp, of: task, to: bot)
                }
            }
        } catch {
            toast(L("群聊投递失败：\(error.localizedDescription)", "Group delivery failed: \(error.localizedDescription)"))
        }
    }

    /// 群任务结束（已回复或失败）：拉入被 @ 的群外 Bot，再把期间触发的消息继续投递出去
    func finishGroupTask(_ task: DispatchTask) {
        guard let groupId = task.groupId else { return }
        try? groupChat.recordCompletion(of: task)
        reloadGroupsFromStore()
        deliverGroupMessages(groupId: groupId)
    }

    private func members(of group: BotGroup) -> [Bot] {
        group.memberIds.compactMap { id in bots.first { $0.id == id } }
    }
}
