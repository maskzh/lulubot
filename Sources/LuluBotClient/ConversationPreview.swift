import LuluBotCore

/// 会话列表最新消息预览：跳过隐藏的内部子代理唤醒提示，优先展示父 Bot 正式回复
public enum ConversationPreview {
    /// 返回最近一条可展示的会话预览文本；全为内部唤醒且无正式回复时返回 nil
    public static func previewText(for tasks: [DispatchTask]) -> String? {
        for task in tasks.reversed() {
            if let replyText = task.reply?.text ?? task.postReplies.last?.text {
                return MarkdownDocument.plainPreview(replyText)
            }
            // 内部唤醒提示不在聊天流展示，也不能当成最新消息预览
            if task.isSubagentWake { continue }
            return task.userFacingPrompt
        }
        return nil
    }

    /// 返回最近一条可展示的会话预览文本；全为内部唤醒且无正式回复时返回 fallback
    public static func text(for tasks: [DispatchTask], fallback: String = "") -> String {
        previewText(for: tasks) ?? fallback
    }

    /// 按对话目标（Bot 的某条话题）生成列表摘要文案
    @MainActor
    public static func subtitle(for target: ChatTarget, mirror: EngineMirror) -> String {
        subtitle(
            for: target.bot,
            thread: target.thread,
            status: mirror.status(of: target.thread, bot: target.bot),
            mirror: mirror
        )
    }

    /// Bot 默认话题摘要（按镜像当前状态自动推导）
    @MainActor
    public static func subtitle(for bot: Bot, mirror: EngineMirror) -> String {
        guard let thread = mirror.defaultThread(for: bot) else {
            return subtitle(for: bot, threadId: bot.id, status: mirror.status(of: bot), fallback: bot.summary ?? "", mirror: mirror)
        }
        return subtitle(for: bot, thread: thread, status: mirror.status(of: thread, bot: bot), mirror: mirror)
    }

    /// 指定话题摘要：等待处理与工作中显示状态说明，否则显示最近一条回复
    @MainActor
    public static func subtitle(for bot: Bot, thread: BotThread, status: BotRuntimeStatus, mirror: EngineMirror) -> String {
        let fallback = thread.isDefault ? (bot.summary ?? "") : thread.title
        return subtitle(for: bot, threadId: thread.id, status: status, fallback: fallback, mirror: mirror)
    }

    @MainActor
    private static func subtitle(
        for bot: Bot,
        threadId: String,
        status: BotRuntimeStatus,
        fallback: String,
        mirror: EngineMirror
    ) -> String {
        if status.state == .blocked {
            return status.message ?? status.state.title
        }
        if let blocked = mirror.subagentBlockedSummary(forThread: threadId) {
            return blocked
        }
        if status.state == .working && mirror.earliestPendingByThread[threadId] != nil {
            // 仅真正展示思考态动作文案的路径订阅工具动作最短展示到期刷新
            _ = mirror.activityDisplayTick
            return status.thinkingLabel(agentName: mirror.agent(for: bot)?.name)
        }
        if let working = mirror.subagentWorkingSummary(forThread: threadId) {
            return working
        }
        return mirror.conversationSummaries[threadId]?.previewText ?? fallback
    }
}
