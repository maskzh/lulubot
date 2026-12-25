import LuluBotCore

/// 会话列表最新消息预览：跳过隐藏的内部子代理唤醒提示，优先展示父 Bot 正式回复
public enum ConversationPreview {
    /// 返回最近一条可展示的会话预览文本；全为内部唤醒且无正式回复时返回 fallback
    public static func text(for tasks: [DispatchTask], fallback: String = "") -> String {
        for task in tasks.reversed() {
            if let replyText = task.reply?.text ?? task.postReplies.last?.text {
                return MarkdownDocument.plainPreview(replyText)
            }
            // 内部唤醒提示不在聊天流展示，也不能当成最新消息预览
            if task.isSubagentWake { continue }
            return task.userFacingPrompt
        }
        return fallback
    }

    /// 按对话目标生成列表摘要文案
    @MainActor
    public static func subtitle(for target: ChatTarget, mirror: EngineMirror) -> String {
        switch target {
        case .bot(let bot):
            return subtitle(for: bot, status: mirror.status(of: bot), mirror: mirror)
        case .group(let group):
            let members = mirror.members(of: group)
            let busy = mirror.busyMembers(of: group).map(\.bot)
            return subtitle(for: group, members: members, busy: busy, mirror: mirror)
        }
    }

    /// Bot 摘要（按镜像当前状态自动推导）
    @MainActor
    public static func subtitle(for bot: Bot, mirror: EngineMirror) -> String {
        subtitle(for: bot, status: mirror.status(of: bot), mirror: mirror)
    }

    /// 群聊摘要（按镜像成员与回应态自动推导）
    @MainActor
    public static func subtitle(for group: BotGroup, mirror: EngineMirror) -> String {
        subtitle(
            for: group,
            members: mirror.members(of: group),
            busy: mirror.busyMembers(of: group).map(\.bot),
            mirror: mirror
        )
    }

    /// Bot 摘要：等待处理与工作中显示状态说明，否则显示最近一条回复
    @MainActor
    public static func subtitle(for bot: Bot, status: BotRuntimeStatus, mirror: EngineMirror) -> String {
        if status.state == .blocked {
            return status.message ?? status.state.title
        }
        if status.state == .working && mirror.earliestPendingByBot[bot.id] != nil {
            return status.thinkingLabel(agentName: mirror.agent(for: bot)?.name)
        }
        return text(for: mirror.tasks(for: bot.id), fallback: bot.summary ?? "")
    }

    /// 群聊摘要：有成员在回应时显示谁在回应，否则显示最近一条发言（带发言人）
    @MainActor
    public static func subtitle(for group: BotGroup, members: [Bot], busy: [Bot], mirror: EngineMirror) -> String {
        if !busy.isEmpty {
            return L("\(busy.map(\.name).joined(separator: "、")) 正在回应", "\(busy.map(\.name).joined(separator: ", ")) responding")
        }
        guard let latest = mirror.tasks(for: group.id).last else {
            return members.map(\.name).joined(separator: "、")
        }
        if let text = latest.reply?.text, latest.isGroupMemberTask {
            return "\(latest.botName)：" + MarkdownDocument.plainPreview(text)
        }
        return latest.userFacingPrompt
    }
}
