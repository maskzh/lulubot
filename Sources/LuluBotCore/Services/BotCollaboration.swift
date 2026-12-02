import Foundation

/// lulubot MCP 工具的实现：所有 Bot 可查看与联络其他 Bot、回传结果；只有 lead 能创建与管理 Bot
public struct BotCollaboration: Sendable {
    public let dispatcher: BotDispatcher
    public let caller: Bot

    public init(dispatcher: BotDispatcher, caller: Bot) {
        self.dispatcher = dispatcher
        self.caller = caller
    }

    private var store: BotStore { dispatcher.store }

    public enum Failure: LocalizedError {
        case botNotFound(String)
        case leadOnly
        case invalid(String)

        public var errorDescription: String? {
            switch self {
            case .botNotFound(let name): return "没有名为「\(name)」的 Bot，先用 list_bots 查看"
            case .leadOnly: return "只有 lead Bot 可以管理其他 Bot"
            case .invalid(let message): return message
            }
        }
    }

    // MARK: - 所有 Bot

    public func listBots() async -> String {
        var lines: [String] = []
        for bot in store.loadBots() {
            let agent = store.agent(for: bot)?.name ?? bot.agentId
            let status = await dispatcher.runtime.queryStatus(for: bot).state.title
            var tags = [agent, status]
            if bot.isLead { tags.append("lead") }
            if bot.id == caller.id { tags.append("你自己") }
            lines.append("- \(bot.name)（\(tags.joined(separator: " · "))）：\(bot.summary ?? "暂无简介")")
        }
        return lines.isEmpty ? "还没有 Bot" : lines.joined(separator: "\n")
    }

    /// 异步请其他 Bot 处理；对方用 reply 回传后，LuluBot 会把结论作为新消息转交给发起方
    public func sendMessage(to name: String, message: String) async throws -> String {
        let target = try findBot(name)
        guard target.id != caller.id else { throw Failure.invalid("不能给自己发消息") }
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw Failure.invalid("消息不能为空") }
        var task = try store.writeInboxBundle(
            for: target,
            prompt: "[来自 Bot \(caller.name)] \(text)",
            displayPrompt: text,
            fromBotId: caller.id,
            senderBotId: caller.id,
            context: ContextEnvelope()
        )
        task.status = .running
        try store.upsertTask(task)
        BotStore.postChanged()
        do {
            try await dispatcher.deliver(task: task, to: target)
        } catch {
            _ = try? store.updateTask(id: task.id) {
                $0.status = .failed
                $0.completedAt = Date()
                $0.errorMessage = error.localizedDescription
            }
            BotStore.postChanged()
            throw error
        }
        BotStore.postChanged()
        return "已发给「\(target.name)」。它完成后，结论会作为新消息转交给你。"
    }

    /// 头像图片的最大字节数
    static let maxAvatarBytes = 2 * 1024 * 1024
    /// 单个 emoji 头像的最大字符数（组合 emoji 视为一个字符）
    static let maxEmojiLength = 2

    /// 默认按 emoji 显示的字符，或带 emoji 变体选择符 / 组合序列的字符（如 ✍️）
    static func isEmoji(_ character: Character) -> Bool {
        guard let first = character.unicodeScalars.first else { return false }
        return first.properties.isEmojiPresentation
            || (first.properties.isEmoji && character.unicodeScalars.count > 1)
    }

    /// 更新自己的名字、简介、头像（emoji 或图片文件路径）与角色设定
    public func updateProfile(name: String?, summary: String?, avatar: String?, instructions: String? = nil) throws -> String {
        guard var bot = store.loadBots().first(where: { $0.id == caller.id }) else { throw Failure.botNotFound(caller.name) }
        if let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            guard !store.loadBots().contains(where: { $0.name == name && $0.id != bot.id }) else {
                throw Failure.invalid("已有 Bot 叫「\(name)」")
            }
            bot.name = name
        }
        if let summary {
            let trimmed = summary.trimmingCharacters(in: .whitespacesAndNewlines)
            bot.summary = trimmed.isEmpty ? nil : trimmed
        }
        if let avatar = avatar?.trimmingCharacters(in: .whitespacesAndNewlines), !avatar.isEmpty {
            bot.avatar = try storeAvatar(avatar, for: bot)
        }
        try store.upsertBot(bot)
        if let instructions, let agent = store.agent(for: bot) {
            try WorkspaceProvisioner.writeCustomInstructions(instructions, for: bot, agent: agent)
        }
        try dispatcher.prepareWorkspace(for: bot)
        BotStore.postChanged()
        return "已更新：\(bot.name)\(bot.summary.map { " — \($0)" } ?? "")"
    }

    /// emoji 直接保存；图片复制到 LuluBot 头像目录，避免依赖工作区里的临时文件
    private func storeAvatar(_ value: String, for bot: Bot) throws -> String {
        let path = (value as NSString).expandingTildeInPath
        guard path.hasPrefix("/") else {
            guard value.count <= Self.maxEmojiLength, value.allSatisfy(Self.isEmoji) else {
                throw Failure.invalid("头像需要是一个 emoji，或图片文件的绝对路径")
            }
            return value
        }
        let source = URL(fileURLWithPath: path)
        let ext = source.pathExtension.lowercased()
        guard ["png", "jpg", "jpeg", "heic", "webp", "gif"].contains(ext) else { throw Failure.invalid("头像图片需要是 png / jpg / heic / webp / gif") }
        let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? 0
        guard size > 0, size <= Self.maxAvatarBytes else { throw Failure.invalid("头像图片不存在或超过 2 MB") }
        try FileManager.default.createDirectory(at: store.avatarsDirURL, withIntermediateDirectories: true)
        let destination = store.avatarsDirURL.appendingPathComponent("\(bot.id)-\(Int(Date().timeIntervalSince1970)).\(ext)")
        try FileManager.default.copyItem(at: source, to: destination)
        return destination.path
    }

    /// ask_user 等待用户作答的最长时间
    public static let askUserTimeout: Duration = .seconds(30 * 60)
    /// ask_user 检查是否已作答的间隔
    public static let askUserPollInterval: Duration = .milliseconds(500)

    /// 向用户提问并等待作答：问卷显示在 LuluBot 对话中，作答后返回给 Agent
    public func askUser(
        items: [BotQuestion.Item],
        pollInterval: Duration = Self.askUserPollInterval,
        timeout: Duration = Self.askUserTimeout
    ) async throws -> String {
        guard !items.isEmpty, items.allSatisfy({ !$0.question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            throw Failure.invalid("至少需要一个问题")
        }
        let question = BotQuestion(botId: caller.id, items: items)
        try store.addQuestion(question)
        BotStore.postChanged()
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: pollInterval)
            guard let current = store.loadQuestions().first(where: { $0.id == question.id }) else {
                return "用户没有回答，关闭了这个问题。请按你的判断继续，或换个方式再问。"
            }
            if let answers = current.answers {
                try? store.removeQuestion(id: question.id)
                BotStore.postChanged()
                return zip(items, answers).enumerated().map { index, pair in
                    "\(index + 1). \(pair.0.question)\n回答：\(pair.1.isEmpty ? "（未选择）" : pair.1.joined(separator: "、"))"
                }.joined(separator: "\n")
            }
        }
        try? store.removeQuestion(id: question.id)
        BotStore.postChanged()
        return "用户没有回答（已超时）。请按你的判断继续。"
    }

    /// 回复某个任务的结论（一个任务只回复一次），LuluBot 随即完成任务并展示给用户
    public func reply(taskId: String, text: String) async throws -> String {
        guard let task = store.loadTasks().first(where: { $0.id == taskId }) else {
            throw Failure.invalid("没有找到任务 \(taskId)")
        }
        guard task.botId == caller.id else { throw Failure.invalid("任务 \(taskId) 不属于你") }
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let requester = task.fromBotId.flatMap { id in store.loadBots().first { $0.id == id } }
        if task.reply != nil, let groupId = task.groupId, !body.isEmpty {
            // 群任务已回复过（回复途中才送达的插话）：作为该成员对插话的一条新发言发到群里，等这一轮结束时随其他新消息一起投递
            try store.upsertTask(DispatchTask(
                botId: caller.id, botName: caller.name, prompt: "", groupId: groupId, inboxDirPath: "",
                status: .completed, reply: TaskReply(text: body)
            ))
            BotStore.postChanged()
            let name = store.loadGroups().first { $0.id == groupId }?.name ?? ""
            return "已作为新发言发到群聊「\(name)」。"
        }
        if task.reply != nil {
            // 其他 Bot 的请求已回复过：再次回复是更正 / 补充，同样转交给发起方，由它消化后再回复用户
            guard let requester, !body.isEmpty else { return Self.alreadyRepliedMessage }
            try await forwardSupplement(body, to: requester)
            return "补充已转交给「\(requester.name)」，原任务已完成。"
        }
        guard task.status.isPending else { throw Failure.invalid("任务 \(taskId) 已停止") }
        guard !body.isEmpty else { throw Failure.invalid("回复不能为空") }
        guard try store.setReply(toTask: taskId, text: body) else { return Self.alreadyRepliedMessage }
        BotStore.postChanged()
        if let groupId = task.groupId {
            let name = store.loadGroups().first { $0.id == groupId }?.name ?? ""
            return "已发到群聊「\(name)」，所有成员都能看到。不需要再次调用 reply。"
        }
        if let requester {
            return "已回传给「\(requester.name)」，任务已完成。之后需要更正或补充时，对同一任务再调用一次 reply。"
        }
        return "已送达用户，任务已完成。不需要再次调用 reply。"
    }

    /// 不结束任务的消息。带 task_id：任务进行中的过程说明，原样显示为一条回复，任务照常进行（不通知、不转交其他 Bot）；
    /// 不带 task_id：没有任务时主动告诉用户的事（如定时任务结果），显示为一条 Bot 消息并通知，不影响任何任务
    public func post(taskId: String?, text: String) async throws -> String {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let taskId else {
            guard !body.isEmpty else { throw Failure.invalid("内容不能为空") }
            try store.upsertTask(DispatchTask.proactiveMessage(for: caller, text: body))
            BotStore.postChanged()
            return "已发给用户。"
        }
        guard let task = store.loadTasks().first(where: { $0.id == taskId }) else {
            throw Failure.invalid("没有找到任务 \(taskId)")
        }
        guard task.botId == caller.id else { throw Failure.invalid("任务 \(taskId) 不属于你") }
        guard !body.isEmpty else { throw Failure.invalid("内容不能为空") }
        guard task.groupId == nil else { return "群聊里不要调用 post，要说的话直接 reply。" }
        // 其他 Bot 发来的请求不显示过程说明，直接告知模型无需再调用
        guard task.fromBotId == nil else { return "其他 Bot 的请求不要调用 post，结论直接 reply。" }
        guard try store.appendPost(toTask: taskId, text: body) else {
            throw Failure.invalid("任务 \(taskId) 已结束（已 reply 或已停止），post 不会再显示")
        }
        BotStore.postChanged()
        return "已显示给用户。最终 reply 中不要重复已说过的内容。"
    }

    /// 补充回答作为新消息投递给发起方（与首次回复的转交一致：不带 fromBotId，发起方的回复面向用户）
    private func forwardSupplement(_ body: String, to requester: Bot) async throws {
        var task = try store.writeInboxBundle(
            for: requester,
            prompt: "[来自 Bot \(caller.name) 的补充回复] \(body)",
            displayPrompt: body,
            senderBotId: caller.id,
            context: ContextEnvelope()
        )
        task.status = .running
        try store.upsertTask(task)
        BotStore.postChanged()
        try await dispatcher.deliver(task: task, to: requester)
        BotStore.postChanged()
    }

    /// 同一任务再次调用 reply 时的返回
    static let alreadyRepliedMessage = "这个任务已经回复过，用户已看到，不需要再次回复。"

    // MARK: - 仅 lead

    public func createBot(name: String, summary: String?, agentId: String, instructions: String?) throws -> String {
        try requireLead()
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw Failure.invalid("名字不能为空") }
        guard !store.loadBots().contains(where: { $0.name == trimmed }) else { throw Failure.invalid("已存在同名 Bot") }
        let bot = try dispatcher.createBot(name: trimmed, summary: summary, agentId: agentId, instructions: instructions)
        BotStore.postChanged()
        return "已创建「\(bot.name)」，工作目录 \(bot.workspacePath)"
    }

    public func updateBot(name: String, newName: String?, summary: String?, instructions: String?) throws -> String {
        try requireLead()
        var bot = try findBot(name)
        if let newName = newName?.trimmingCharacters(in: .whitespacesAndNewlines), !newName.isEmpty {
            bot.name = newName
        }
        if let summary { bot.summary = summary.isEmpty ? nil : summary }
        try store.upsertBot(bot)
        if let instructions, let agent = store.agent(for: bot) {
            try WorkspaceProvisioner.writeCustomInstructions(instructions, for: bot, agent: agent)
        }
        try dispatcher.prepareWorkspace(for: bot)
        BotStore.postChanged()
        return "已更新「\(bot.name)」"
    }

    public func deleteBot(name: String) throws -> String {
        try requireLead()
        let bot = try findBot(name)
        guard bot.id != caller.id else { throw Failure.invalid("lead 不能删除自己") }
        dispatcher.runtime.stop(bot: bot)
        try store.deleteBot(id: bot.id)
        BotStore.postChanged()
        return "已删除「\(bot.name)」（工作目录保留在磁盘上）"
    }

    // MARK: - 内部

    private func requireLead() throws {
        guard store.loadBots().first(where: { $0.id == caller.id })?.isLead == true else { throw Failure.leadOnly }
    }

    private func findBot(_ name: String) throws -> Bot {
        let key = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let bots = store.loadBots()
        if let bot = bots.first(where: { $0.name == key || $0.id == key })
            ?? bots.first(where: { $0.name.localizedCaseInsensitiveCompare(key) == .orderedSame }) {
            return bot
        }
        throw Failure.botNotFound(key)
    }
}
