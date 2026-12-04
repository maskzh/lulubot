import LuluBotCore
import LuluBotKit
import Foundation

// MARK: - 任务投递与 Bot 交互回应

extension AppState {
    // MARK: - Bot 的交互卡片与授权

    func submitSurfaceAction(
        _ surface: BotSurface,
        actionName: String,
        context: [String: A2UIValue]?,
        data: [String: A2UIValue]?
    ) {
        send(.submitSurfaceAction(surface, actionName: actionName, context: context, data: data))
    }

    func dismissSurface(_ surface: BotSurface) { send(.dismissSurface(surface)) }
    func answerBlocked(_ bot: Bot, text: String) { send(.answerBlocked(bot, text: text)) }
    func respondToPermission(_ bot: Bot, allow: Bool) { send(.respondToPermission(bot, allow: allow)) }

    // MARK: - 任务投递

    func dispatchDraft(for targetBot: Bot? = nil) {
        guard let bot = targetBot ?? selectedBot else {
            statusBanner = L("请先创建一个 Bot", "Create a Bot first")
            return
        }
        let currentDraft = draft(for: bot.id)
        let trimmed = Self.trimmedSegments(currentDraft.segments)
        let envelope = contextEnvelope(for: bot.id)
        guard trimmed.hasContent || envelope.hasPayload else {
            statusBanner = L("请输入指令或附加内容", "Enter a message or attach content")
            return
        }

        let displayPrompt = trimmed.plainText.trimmingCharacters(in: .whitespacesAndNewlines)

        // 汇总内联能力/技能/Bot 标签（以及手动敲入的纯文本 @ 引用），生成结构化能力提示
        let catalog = buildMentionCatalog(for: bot)
        let hintByRef = Dictionary(catalog.compactMap { item in item.agentHint.map { (item.referenceName, $0) } }, uniquingKeysWith: { first, _ in first })
        var seenHints = Set<String>()
        var prefixes: [String] = []
        func appendHint(_ hint: String) {
            if seenHints.insert(hint).inserted { prefixes.append(hint) }
        }
        for token in trimmed.inlineTokens {
            guard let ref = token.referenceName else { continue }
            if let custom = hintByRef[ref] {
                appendHint(custom)
            } else {
                switch token.kind {
                case .skill: appendHint("使用技能 \(ref)")
                case .bot: appendHint("与 Bot「\(ref)」协作（send_message）")
                case .reminders, .calendar, .notes, .shortcuts, .memory, .tool:
                    appendHint("使用工具 \(ref)")
                default: break
                }
            }
        }
        let plainMentions = MentionParser.extractMentions(in: displayPrompt, catalog: catalog)
        for item in plainMentions {
            if let custom = item.agentHint {
                appendHint(custom)
            } else {
                switch item.category {
                case .skill: appendHint("使用技能 \(item.referenceName)")
                case .tool: appendHint("使用工具 \(item.referenceName)")
                case .bot: appendHint("与 Bot「\(item.referenceName)」协作（send_message）")
                }
            }
        }

        let basePrompt = displayPrompt.isEmpty ? "请分析附带的上下文内容并给出简明结论。" : displayPrompt
        let effectivePrompt = prefixes.isEmpty ? basePrompt : "[\(prefixes.joined(separator: "、"))] \(basePrompt)"

        isDispatching = true
        statusBanner = nil
        Task { @MainActor in
            do {
                let (context, segments) = try await uploadForServer(envelope, segments: trimmed.isEmpty ? nil : trimmed)
                try await client.request(.dispatchUserMessage(
                    bot,
                    prompt: effectivePrompt,
                    displayPrompt: displayPrompt,
                    segments: segments,
                    context: context
                ))
                clearDraft(for: bot.id, revision: currentDraft.revision)
            } catch {
                statusBanner = L("投递失败：\(error.localizedDescription)", "Delivery failed: \(error.localizedDescription)")
            }
            isDispatching = false
        }
    }

    /// 远程 server 读不到本机文件：先把截图与附件上传，把上下文里的路径换成 server 上的路径
    /// （内联标签按 contextKey 由 server 落盘时一并改写）
    func uploadForServer(_ envelope: ContextEnvelope, segments: [MessageSegment]?) async throws -> (ContextEnvelope, [MessageSegment]?) {
        guard isRemote else { return (envelope, segments) }
        var context = envelope
        if let path = context.screenshotTempPath {
            context.screenshotTempPath = try await client.upload(fileURL: URL(fileURLWithPath: path))
        }
        for index in context.attachments.indices where context.attachments[index].kind != .url {
            context.attachments[index].pathOrURL = try await client.upload(fileURL: URL(fileURLWithPath: context.attachments[index].pathOrURL))
            // 上传目录每次 server 启动都会清空，落盘时需拷进 inbox
            context.attachments[index].isTemporary = true
        }
        return (context, segments)
    }

    func clearDraft(for botId: String, revision: Int) {
        var cleared = ComposerDraft(botKey: botId, segments: [], revision: revision + 1)
        cleared.botKey = botId
        draftsByBot[botId] = cleared
        contextsByBot[botId] = ContextEnvelope()
    }

    /// 重新投递失败或已停止的任务（复用原 inbox 与上下文）
    func retryTask(_ task: DispatchTask) { send(.retryTask(task)) }

    /// 停止当前任务（并中断运行中的 Agent）
    func cancelTask(_ task: DispatchTask) { send(.cancelTask(task)) }

    /// 停止对话里所有进行中的任务（群聊为全部成员）
    func stopConversation(_ conversationId: String) { send(.stopConversation(conversationId)) }
}
