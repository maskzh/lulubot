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
}
