import Foundation

/// 群聊编排：成员管理、按规则把新消息投递给成员、成员发言后拉入被 @ 的群外 Bot。
/// - 用户发言没 @ 任何 Bot 时投递给全体成员，@ 了就只投递给被 @ 的；Bot 的发言只投递给它 @ 到的成员；收到投递的成员必须 reply（与单聊一样没回复会被提醒）
/// - 投递时附带该成员上次之后的全部群消息（没触发它的 Bot 发言也作为上下文带上）
/// - 群消息都是任务记录（见 `BotGroup`）；每个成员同一时间最多一个进行中的群任务，期间触发它的消息在它回复前作为补充插进当前任务，回复后等这一轮结束再补投
/// - 时序：群消息按发出时间排列（成员发言取 reply 时间），对话流与投递看到的顺序一致
public struct GroupChat: Sendable {
    public let store: BotStore

    public init(store: BotStore) {
        self.store = store
    }

    public enum Failure: LocalizedError {
        case invalidMembers
        case collaborationDisabled(String)
        case groupNotFound

        public var errorDescription: String? {
            switch self {
            case .invalidMembers: return L("群聊需要 \(BotGroup.minMembers)–\(BotGroup.maxMembers) 个 Bot", "A group needs \(BotGroup.minMembers)–\(BotGroup.maxMembers) Bots")
            case .collaborationDisabled(let name): return L("Bot「\(name)」未开启协作能力，无法加入群聊", "Bot \"\(name)\" has collaboration disabled and cannot join a group")
            case .groupNotFound: return L("群聊已不存在", "The group no longer exists")
            }
        }
    }

    /// 创建群：成员去重保序且都必须存在并开启协作；名字为空时用成员名拼接
    @discardableResult
    public func createGroup(name: String, memberIds: [String]) throws -> BotGroup {
        let bots = store.loadBots()
        let botById = Dictionary(uniqueKeysWithValues: bots.map { ($0.id, $0) })
        var seen = Set<String>()
        let members = memberIds.filter { seen.insert($0).inserted }
        guard (BotGroup.minMembers...BotGroup.maxMembers).contains(members.count),
              members.allSatisfy({ botById[$0] != nil }) else { throw Failure.invalidMembers }
        if let disabled = members.compactMap({ botById[$0] }).first(where: { !$0.isToolGroupEnabled(.collaboration) }) {
            throw Failure.collaborationDisabled(disabled.name)
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let group = BotGroup(name: trimmed.isEmpty ? Self.defaultName(memberIds: members, bots: bots) : trimmed, memberIds: members)
        try store.upsertGroup(group)
        return group
    }

    /// 未命名时的群名：成员名拼接
    public static func defaultName(memberIds: [String], bots: [Bot]) -> String {
        memberIds.compactMap { id in bots.first { $0.id == id }?.name }.joined(separator: "、")
    }

    /// 用户在群里发言（附带的上下文归档到群目录；@ 到的群外 Bot 随之入群）
    @discardableResult
    public func postUserMessage(
        groupId: String,
        prompt: String,
        segments: [MessageSegment]? = nil,
        context: ContextEnvelope = ContextEnvelope()
    ) throws -> DispatchTask {
        guard let group = store.loadGroups().first(where: { $0.id == groupId }) else { throw Failure.groupNotFound }
        let post = try store.writeGroupPost(for: group, prompt: prompt, displayPrompt: prompt, segments: segments, context: context)
        try inviteMentionedBots(in: prompt, groupId: groupId)
        return post
    }

    /// 群任务结束：发言里 @ 到的群外 Bot 拉进群（发言方未开启协作时忽略）
    public func recordCompletion(of task: DispatchTask) throws {
        guard task.isGroupMemberTask, let groupId = task.groupId, let reply = task.reply?.text else { return }
        guard store.loadBots().first(where: { $0.id == task.botId })?.isToolGroupEnabled(.collaboration) == true else { return }
        try inviteMentionedBots(in: reply, groupId: groupId)
    }

    /// 一次投递：空闲成员开一个新任务；正在处理且还没回复的成员，作为补充插进当前任务（与单聊插话一致，合并处理后只回复一次）
    public enum Delivery {
        case task(DispatchTask, Bot)
        case followUp(TaskFollowUp, of: DispatchTask, Bot)

        public var bot: Bot {
            switch self {
            case .task(_, let bot), .followUp(_, _, let bot): return bot
            }
        }

        /// 新开的任务，或补充插进的那个进行中任务
        public var task: DispatchTask {
            switch self {
            case .task(let task, _), .followUp(_, let task, _): return task
            }
        }
    }

    /// 为被触发（未看过的消息里有用户发言或 @ 它的发言）的成员写好投递并记入已看过，返回待发送的投递（发送由调用方完成）。
    /// 已回复但这一轮还没结束、或还在排队的成员先不投，等它这一轮结束后再合并补投
    public func prepareDeliveries(groupId: String) throws -> [Delivery] {
        guard let group = store.loadGroups().first(where: { $0.id == groupId }) else { return [] }
        let tasks = store.loadTasks()
        let messages = GroupMessage.messages(from: tasks, groupId: groupId)
        let botStreak = messages.count - 1 - (messages.lastIndex { $0.senderBotId == nil } ?? -1)
        guard !messages.isEmpty, botStreak < BotGroup.maxBotMessagesPerUserMessage else { return [] }

        let pending = tasks.filter { $0.groupId == groupId && $0.isGroupMemberTask && $0.status.isPending }
        let bots = store.loadBots()
        var deliveries: [Delivery] = []
        for memberId in group.memberIds {
            guard let bot = bots.first(where: { $0.id == memberId }),
                  bot.isToolGroupEnabled(.collaboration) else { continue }
            let running = pending.first { $0.botId == memberId }
            if let running, running.status != .running || running.reply != nil { continue }
            let seen = Set(group.seenIds[memberId] ?? [])
            let unseen = messages.filter { $0.senderBotId != memberId && !seen.contains($0.id) }
            // 没被触发时不记已看过：这些消息留到下次触发时作为上下文一起投递
            guard unseen.contains(where: { Self.triggers($0, bot, bots: bots) }) else { continue }
            // 用户发言带的附件、截图等上下文：取未看过里最近一条带上下文的发言，一并归档到成员的 inbox
            let context = unseen.reversed().lazy
                .compactMap { message in tasks.first { $0.id == message.id && $0.isGroupPost }?.loadContext() }
                .first { $0.hasPayload } ?? ContextEnvelope()
            let prompt = Self.prompt(group: group, recipient: bot, unseen: unseen, bots: bots, isFollowUp: running != nil)
            if let running {
                guard let (updated, followUp) = try store.appendFollowUp(toTask: running.id, for: bot, prompt: prompt, context: context) else {
                    continue
                }
                deliveries.append(.followUp(followUp, of: updated, bot))
            } else {
                let task = try store.writeInboxBundle(for: bot, prompt: prompt, groupId: groupId, context: context)
                deliveries.append(.task(task, bot))
            }
            // 已看过只保留仍存在的消息（群消息随任务一起裁剪），记录不会无限增长
            let liveIds = Set(messages.map(\.id))
            try store.updateGroup(id: groupId) { latest in
                latest.seenIds[memberId] = (latest.seenIds[memberId] ?? []).filter(liveIds.contains) + unseen.map(\.id)
            }
        }
        return deliveries
    }

    /// 这条消息是否要求该成员回应：@ 了它，或是没 @ 任何 Bot 的用户发言（接收方或发送方 Bot 未开启协作时均不触发）
    static func triggers(_ message: GroupMessage, _ bot: Bot, bots: [Bot]) -> Bool {
        guard bot.isToolGroupEnabled(.collaboration) else { return false }
        if let senderBotId = message.senderBotId,
           bots.first(where: { $0.id == senderBotId })?.isToolGroupEnabled(.collaboration) == false {
            return false
        }
        if message.text.contains("@\(bot.name)") { return true }
        return message.senderBotId == nil && !bots.contains { message.text.contains("@\($0.name)") }
    }

    /// 投递给成员的消息：群名与成员、未读消息、是否被 @，以及发言规则
    static func prompt(group: BotGroup, recipient: Bot, unseen: [GroupMessage], bots: [Bot], isFollowUp: Bool = false) -> String {
        let name = { (id: String?) in id.flatMap { id in bots.first { $0.id == id }?.name } ?? "用户" }
        let members = group.memberIds.compactMap { id in bots.first { $0.id == id && $0.isToolGroupEnabled(.collaboration) } }
            .map { $0.id == recipient.id ? "\($0.name)（你）" : $0.name }
            .joined(separator: "、")
        let shown = unseen.suffix(BotGroup.maxContextMessages)
        let omitted = unseen.count - shown.count
        let omittedNote = omitted > 0 ? "（更早的 \(omitted) 条已省略）" : ""
        var lines = [isFollowUp
            ? "[群聊「\(group.name)」补充] 你处理期间群里的新消息\(omittedNote)："
            : "[群聊「\(group.name)」] 成员：\(members) 和用户。你上次之后的新消息\(omittedNote)："]
        lines += shown.map { "〔\(name($0.senderBotId))〕\($0.text)" }
        let mentioners = shown.filter { $0.text.contains("@\(recipient.name)") }.map { name($0.senderBotId) }
        if !mentioners.isEmpty {
            lines.append("\(Array(Set(mentioners)).sorted().joined(separator: "、")) @ 了你。")
        }
        lines.append(isFollowUp
            ? "还没 reply 就和手上的事合并处理，只 reply 一次；已经 reply 过就把它当新消息，单独 reply 回应（不用改之前的回复）。"
            : "用 reply 把你的回应发到群里（所有人都看得到）。需要某个成员接着处理时在发言里 @ 他，只有被 @ 的成员会收到你的发言。")
        return lines.joined(separator: "\n")
    }

    /// 手打的 `@Bot名` 转成与 @ 菜单一致的 Bot 胶囊：仅匹配已开启协作的 Bot，名字长的优先匹配，`@` 前是字母数字（如邮箱）时不算
    public static func tokenizingMentions(in segments: [MessageSegment], bots: [Bot]) -> [MessageSegment] {
        let eligible = bots.filter { $0.isToolGroupEnabled(.collaboration) }
        let names = eligible.map(\.name).filter { !$0.isEmpty }.sorted { $0.count > $1.count }
        return segments.flatMap { segment -> [MessageSegment] in
            guard case .text(let text) = segment else { return [segment] }
            var result: [MessageSegment] = []
            var pending = ""
            var index = text.startIndex
            while index < text.endIndex {
                let isBoundary = index == text.startIndex || !(text[text.index(before: index)].isLetter || text[text.index(before: index)].isNumber)
                if text[index] == "@", isBoundary,
                   let name = names.first(where: { text[text.index(after: index)...].hasPrefix($0) }),
                   let bot = eligible.first(where: { $0.name == name }) {
                    if !pending.isEmpty { result.append(.text(pending)) }
                    pending = ""
                    result.append(.token(InlineToken(kind: .bot, title: bot.name, symbol: "person.crop.circle", detail: bot.summary, referenceName: bot.name)))
                    index = text.index(index, offsetBy: bot.name.count + 1)
                } else {
                    pending.append(text[index])
                    index = text.index(after: index)
                }
            }
            if !pending.isEmpty { result.append(.text(pending)) }
            return result
        }
    }

    /// 把消息里 @ 到的已开启协作的群外 Bot 拉进群（不超过成员上限）
    private func inviteMentionedBots(in text: String, groupId: String) throws {
        let mentioned = store.loadBots()
            .filter { $0.isToolGroupEnabled(.collaboration) && text.contains("@\($0.name)") }
            .map(\.id)
        guard !mentioned.isEmpty else { return }
        try store.updateGroup(id: groupId) { group in
            for id in mentioned where !group.memberIds.contains(id) && group.memberIds.count < BotGroup.maxMembers {
                group.memberIds.append(id)
            }
        }
    }
}
