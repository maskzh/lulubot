import Foundation
import LuluBotCore
import LuluBotKit

/// 对话对象：单个 Bot 或群聊。群聊与单聊共用同一套对话面板、对话流、输入框与独立窗口，
/// 会话 id（草稿、上下文、对话模型、窗口的键）单聊是 Bot id，群聊是群 id
enum ChatTarget: Equatable, Identifiable {
    case bot(Bot)
    case group(BotGroup)

    var id: String {
        switch self {
        case .bot(let bot): return bot.id
        case .group(let group): return group.id
        }
    }

    var name: String {
        switch self {
        case .bot(let bot): return bot.name
        case .group(let group): return group.name
        }
    }

    var bot: Bot? {
        if case .bot(let bot) = self { return bot }
        return nil
    }

    var group: BotGroup? {
        if case .group(let group) = self { return group }
        return nil
    }
}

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
        if let bot = bots.first(where: { $0.id == id }) { return .bot(bot) }
        return groups.first { $0.id == id }.map(ChatTarget.group)
    }

    /// 对话里的 Bot：单聊是它自己，群聊是群成员（已删除的 Bot 跳过）
    func members(of target: ChatTarget) -> [Bot] {
        switch target {
        case .bot(let bot): return [bot]
        case .group(let group): return group.memberIds.compactMap { id in bots.first { $0.id == id } }
        }
    }

    /// 群里正在处理的成员及其最早的进行中任务开始时间（按开始先后）
    func busyMembers(of group: BotGroup) -> [(bot: Bot, startedAt: Date)] {
        let pending = tasks.filter { $0.groupId == group.id && $0.isGroupMemberTask && $0.status.isPending }
        return members(of: .group(group)).compactMap { bot in
            pending.filter { $0.botId == bot.id }.map(\.createdAt).min().map { (bot, $0) }
        }
        .sorted { $0.startedAt < $1.startedAt }
    }

    /// 侧栏会话：Bot 与群聊混排（置顶在前，按拖拽保存的顺序）
    var railTargets: [ChatTarget] {
        BotStore.railOrder(bots: bots, groups: groups, saved: railOrder).compactMap(target(for:))
    }

    func isPinned(_ target: ChatTarget) -> Bool {
        switch target {
        case .bot(let bot): return bot.isPinned
        case .group(let group): return group.isPinned
        }
    }

    /// 按给定的侧栏顺序与置顶集合重排（拖拽换位、置顶切换共用）
    func arrangeRail(_ ordered: [String], pinned: Set<String>) {
        let arranged = ordered.filter(pinned.contains) + ordered.filter { !pinned.contains($0) }
        guard arranged != railTargets.map(\.id) || pinned != Set(railTargets.filter(isPinned).map(\.id)) else { return }
        // 拖动时实时调用：先改本地镜像，再交给 server 落盘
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
        send(.arrangeRail(arranged, pinned: pinned))
    }

    /// 置顶 / 取消置顶：置顶的排到置顶区末尾，取消置顶的排到非置顶区开头
    func togglePin(_ target: ChatTarget) {
        var pinned = Set(railTargets.filter(isPinned).map(\.id))
        var order = railTargets.map(\.id).filter { $0 != target.id }
        let wasPinned = pinned.contains(target.id)
        if wasPinned { pinned.remove(target.id) } else { pinned.insert(target.id) }
        order.insert(target.id, at: order.filter { pinned.contains($0) && $0 != target.id }.count)
        arrangeRail(order, pinned: pinned)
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
        let currentDraft = draft(for: group.id)
        // 手打的「@名字」也转成 Bot 标签，与从菜单选的 @ 显示一致
        let trimmed = GroupChat.tokenizingMentions(in: Self.trimmedSegments(currentDraft.segments), bots: bots)
        let envelope = contextEnvelope(for: group.id)
        guard trimmed.hasContent || envelope.hasPayload else { return }
        let text = trimmed.plainText.trimmingCharacters(in: .whitespacesAndNewlines)
        Task { @MainActor in
            do {
                let (context, segments) = try await uploadForServer(envelope, segments: trimmed.isEmpty ? nil : trimmed)
                try await client.request(.postGroupMessage(
                    groupId: group.id,
                    prompt: text.isEmpty ? L("请看附带的内容", "Please check the attached content") : text,
                    segments: segments,
                    context: context
                ))
                clearDraft(for: group.id, revision: currentDraft.revision)
            } catch {
                statusBanner = L("发送失败：\(error.localizedDescription)", "Send failed: \(error.localizedDescription)")
            }
        }
    }
}
