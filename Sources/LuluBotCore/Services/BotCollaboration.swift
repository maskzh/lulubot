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
            case .botNotFound(let name): return "没有名为「\(name)」的 Bot，先用 bot_list 查看"
            case .leadOnly: return "只有 lead Bot 可以管理其他 Bot"
            case .invalid(let message): return message
            }
        }
    }

    // MARK: - 所有 Bot

    public func listBots() async -> String {
        var lines: [String] = []
        for bot in store.loadBots() where bot.isToolGroupEnabled(.collaboration) {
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
        let currentCaller = store.loadBots().first { $0.id == caller.id } ?? caller
        guard currentCaller.isToolGroupEnabled(.collaboration) else {
            throw Failure.invalid("当前 Bot 未开启协作能力")
        }
        let target = try findBot(name)
        guard target.id != caller.id else { throw Failure.invalid("不能给自己发消息") }
        guard target.isToolGroupEnabled(.collaboration) else {
            throw Failure.invalid("Bot「\(target.name)」未开启协作能力")
        }
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw Failure.invalid("消息不能为空") }
        var task = try store.writeTask(
            for: target,
            prompt: text,
            displayPrompt: text,
            fromBotId: caller.id,
            senderBotId: caller.id
        )
        task.status = .running
        try store.upsertTask(task)
        store.notifyChanged()
        do {
            try await dispatcher.deliver(task: task, to: target)
        } catch {
            _ = try? store.updateTask(id: task.id) {
                $0.status = .failed
                $0.completedAt = Date()
                $0.errorMessage = error.localizedDescription
            }
            store.notifyChanged()
            throw error
        }
        store.notifyChanged()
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
        store.notifyChanged()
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

    /// render blocking 模式等待用户作答的最长时间（30 分钟）
    public static let renderCardTimeout: Duration = .seconds(30 * 60)
    /// render blocking 模式轮询状态变化的间隔（500 毫秒）
    public static let renderCardPollInterval: Duration = .milliseconds(500)

    /// 渲染或原地更新一张 A2UI 交互卡片：
    /// - interactive：校验并落盘后立即返回 `{ surface_id, status }`，在消息流中持续可交互
    /// - blocking：校验并落盘后阻塞轮询（500ms，上限 30 分钟）直到 resolved / dismissed，保留记录以便消息流留痕
    public func renderCard(
        surfaceId: String? = nil,
        taskId: String? = nil,
        title: String? = nil,
        mode: BotSurface.Mode = .interactive,
        components: [[String: A2UIValue]],
        data: [String: A2UIValue]? = nil,
        pollInterval: Duration = Self.renderCardPollInterval,
        timeout: Duration = Self.renderCardTimeout
    ) async throws -> String {
        let trimmedSurfaceId = surfaceId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedSurfaceId = (trimmedSurfaceId?.isEmpty == false ? trimmedSurfaceId! : UUID().uuidString.lowercased())

        let trimmedTaskId = taskId?.trimmingCharacters(in: .whitespacesAndNewlines)
        var resolvedTaskId = (trimmedTaskId?.isEmpty == false ? trimmedTaskId : nil)
        var linkedTask: DispatchTask?
        if let explicitTaskId = resolvedTaskId {
            guard let task = store.loadTasks().first(where: { $0.id == explicitTaskId }) else {
                throw Failure.invalid("没有找到任务 \(explicitTaskId)")
            }
            guard task.botId == caller.id else {
                throw Failure.invalid("任务 \(explicitTaskId) 不属于你")
            }
            linkedTask = task
        } else {
            // 未传 task_id 时自动关联当前 Bot 正在运行的带 imSource 任务，避免飞书任务漏发卡片
            linkedTask = store.loadTasks()
                .filter { $0.botId == caller.id && $0.status == .running && $0.imSource != nil }
                .max(by: { $0.createdAt < $1.createdAt })
            if let linkedTask {
                resolvedTaskId = linkedTask.id
            }
        }

        let components = BotSurface.droppingDuplicateChildren(
            BotSurface.taggingExtensionComponents(BotSurface.normalizingBindings(components))
        )
        do {
            try await A2UISurfaceValidator.validate(
                surfaceId: resolvedSurfaceId,
                components: components,
                data: data
            )
        } catch {
            throw Failure.invalid(error.localizedDescription)
        }

        let trimmedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle = (trimmedTitle?.isEmpty == false ? trimmedTitle : nil)
        let now = Date()

        let surface: BotSurface
        if var existing = store.surface(id: resolvedSurfaceId) {
            guard existing.botId == caller.id else {
                throw Failure.invalid("卡片 \(resolvedSurfaceId) 不属于当前 Bot")
            }
            existing.components = components
            if let data { existing.data = data }
            if let resolvedTitle { existing.title = resolvedTitle }
            if let resolvedTaskId { existing.taskId = resolvedTaskId }
            if let imSource = linkedTask?.imSource { existing.imSource = imSource }
            existing.mode = mode
            existing.status = .active
            // Bot 已按提交结果重新渲染，结束「已提交」等待态
            if mode == .interactive { existing.lastAction = nil }
            // 卡片内容已换，上一轮并进来的回复结论不再适用，等本轮回复重新并入
            existing.imReplyText = nil
            existing.updatedAt = now
            surface = existing
        } else {
            surface = BotSurface(
                id: resolvedSurfaceId,
                botId: caller.id,
                taskId: resolvedTaskId,
                imSource: linkedTask?.imSource,
                mode: mode,
                status: .active,
                title: resolvedTitle,
                components: components,
                data: data,
                createdAt: now,
                updatedAt: now
            )
        }

        try store.upsertSurface(surface)
        // 若关联任务已存在回复，同步把 interactive 卡片的 surfaceId 记入 TaskReply.surfaceIds
        if mode == .interactive, let resolvedTaskId {
            _ = try? store.updateTask(id: resolvedTaskId) { task in
                guard var reply = task.reply else { return }
                var ids = reply.surfaceIds ?? []
                if !ids.contains(surface.id) {
                    ids.append(surface.id)
                    reply.surfaceIds = ids
                    task.reply = reply
                }
            }
        }
        store.notifyChanged()

        if mode == .interactive {
            return Self.encodeCardJSON([
                "surface_id": .string(surface.id),
                "status": .string(surface.status.rawValue)
            ])
        }

        func dismissIfStillActive() {
            if (try? store.dismissActiveBlockingSurfaces { $0.id == surface.id }) == true {
                store.notifyChanged()
            }
        }

        let deadline = ContinuousClock.now + timeout
        do {
            while ContinuousClock.now < deadline {
                try await Task.sleep(for: pollInterval)
                guard let current = store.surface(id: surface.id) else {
                    return "用户取消了交互卡片（未作答）。请按你的判断继续，或换个方式询问。"
                }
                switch current.status {
                case .active:
                    continue
                case .dismissed:
                    return "用户取消了交互卡片（未作答）。请按你的判断继续，或换个方式询问。"
                case .resolved:
                    var payload: [String: A2UIValue] = [
                        "surface_id": .string(current.id),
                        "status": .string(current.status.rawValue)
                    ]
                    if let action = current.lastAction {
                        var actionObj: [String: A2UIValue] = [
                            "name": .string(action.name)
                        ]
                        if let context = action.context {
                            actionObj["context"] = .object(context)
                        }
                        if let actionData = action.data {
                            actionObj["data"] = .object(actionData)
                        }
                        payload["action"] = .object(actionObj)
                    }
                    if let data = current.data {
                        payload["data"] = .object(data)
                    }
                    return Self.encodeCardJSON(payload)
                }
            }
        } catch {
            dismissIfStillActive()
            throw error
        }

        dismissIfStillActive()
        return "用户未在规定时间内响应交互卡片（已超时）。请按你的判断继续。"
    }

    private static func encodeCardJSON(_ object: [String: A2UIValue]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(object),
              let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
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
                botId: caller.id, botName: caller.name, prompt: "", groupId: groupId,
                status: .completed, reply: TaskReply(text: body)
            ))
            store.notifyChanged()
            let name = store.loadGroups().first { $0.id == groupId }?.name ?? ""
            return "已作为新发言发到群聊「\(name)」。"
        }
        if task.reply != nil {
            // 单聊用户任务在 reply 之前已收到过补充：Agent 晚一步消费到该补充后再次 reply，将前一条归入 postReplies，新内容成为最终 reply
            if task.groupId == nil, task.fromBotId == nil, !task.followUps.isEmpty {
                guard !body.isEmpty else { return Self.alreadyRepliedMessage }
                guard try store.replaceReplyArchivingPrevious(toTask: taskId, text: body) else { return Self.alreadyRepliedMessage }
                store.notifyChanged()
                return "补充回复已送达用户。"
            }
            // 其他 Bot 的请求已回复过：再次回复是更正 / 补充，同样转交给发起方，由它消化后再回复用户
            guard let requester, !body.isEmpty else { return Self.alreadyRepliedMessage }
            try await forwardSupplement(body, to: requester)
            return "补充已转交给「\(requester.name)」，原任务已完成。"
        }
        guard task.status.isPending else { throw Failure.invalid("任务 \(taskId) 已停止") }
        guard !body.isEmpty else { throw Failure.invalid("回复不能为空") }
        guard try store.setReply(toTask: taskId, text: body) else { return Self.alreadyRepliedMessage }
        store.notifyChanged()
        if let groupId = task.groupId {
            let name = store.loadGroups().first { $0.id == groupId }?.name ?? ""
            return "已发到群聊「\(name)」，所有成员都能看到。不需要再次调用 reply。"
        }
        if let requester {
            return "已回传给「\(requester.name)」，任务已完成。之后需要更正或补充时，对同一任务再调用一次 reply。"
        }
        if !task.followUps.isEmpty {
            return "已送达用户。如还有尚未处理的补充消息，处理完后再调用一次 reply。"
        }
        return "已送达用户，任务已完成。不需要再次调用 reply。"
    }

    /// 不结束任务的消息。带 task_id：任务进行中的过程说明，原样显示为一条回复，任务照常进行（不通知、不转交其他 Bot）；
    /// 不带 task_id：没有任务时主动告诉用户的事（如定时任务结果），显示为一条 Bot 消息并通知，不影响任何任务
    public func post(taskId: String?, text: String, label: String? = nil) async throws -> String {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let taskId else {
            guard !body.isEmpty else { throw Failure.invalid("内容不能为空") }
            try store.upsertTask(DispatchTask.proactiveMessage(for: caller, text: body, label: label))
            store.notifyChanged()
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
        store.notifyChanged()
        return "已显示给用户。最终 reply 中不要重复已说过的内容。"
    }

    /// 补充回答作为新消息投递给发起方（与首次回复的转交一致：不带 fromBotId，发起方的回复面向用户）
    private func forwardSupplement(_ body: String, to requester: Bot) async throws {
        var task = try store.writeTask(
            for: requester,
            prompt: body,
            displayPrompt: body,
            senderBotId: caller.id
        )
        task.status = .running
        try store.upsertTask(task)
        store.notifyChanged()
        try await dispatcher.deliver(task: task, to: requester)
        store.notifyChanged()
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
        store.notifyChanged()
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
        store.notifyChanged()
        return "已更新「\(bot.name)」"
    }

    public func deleteBot(name: String) throws -> String {
        try requireLead()
        let bot = try findBot(name)
        guard bot.id != caller.id else { throw Failure.invalid("lead 不能删除自己") }
        dispatcher.runtime.stop(bot: bot)
        for schedule in store.schedules(for: bot.id) where schedule.sessionMode == .isolated {
            dispatcher.runtime.stop(bot: bot.scheduleSession(for: schedule, hasConversation: false))
        }
        try? store.removeAgentSessions { $0 == bot.herdrSessionName || Bot.isScheduleSessionName($0, base: bot.herdrSessionName) }
        try store.deleteBot(id: bot.id)
        store.notifyChanged()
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
