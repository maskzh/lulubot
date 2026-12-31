import Foundation

/// 参与块间距计算的一块：对话行与尾行（思考中、子代理）统一用它描述
public struct TranscriptBlock: Equatable, Sendable {
    public enum Role: Equatable, Sendable {
        /// 时间分隔、新话题分割线
        case divider
        /// 用户消息、其他 Bot 发来的请求胶囊
        case user
        /// Bot 回复的各块（含 post、挂在回复下的卡片）
        case reply
        /// 失败 / 停止状态行
        case notice
        /// 不挂在回复下的独立卡片
        case card
        /// Mac 悬停操作栏（不可见时也占位）
        case actionBar
        /// 尾行：思考中、子代理
        case working
    }

    public let role: Role
    /// 所属条目：同一条目内相邻的块为块内间距
    public let entryId: String?
    /// 所属任务（轮次）
    public let taskId: String?
    /// 发言人：用户为 `user`，Bot 为其 ID
    public let speaker: String?
    /// 带 task_id 的 post 过程说明（之后仍在思考属于同一发言人连续）
    public let isPost: Bool
    /// 回复正文的 Markdown 分片：相邻分片按原生 Markdown 段落间距衔接，视觉零接缝
    public let isMarkdownChunk: Bool

    public init(role: Role, entryId: String? = nil, taskId: String? = nil, speaker: String? = nil, isPost: Bool = false, isMarkdownChunk: Bool = false) {
        self.role = role
        self.entryId = entryId
        self.taskId = taskId
        self.speaker = speaker
        self.isPost = isPost
        self.isMarkdownChunk = isMarkdownChunk
    }

    /// 用户发言人标识
    static let userSpeaker = "user"
    /// 单聊尾行（思考中与子代理）共用的条目标识，两者之间为块内间距
    private static let botTailEntryId = "tail-bot"

    public static let divider = TranscriptBlock(role: .divider)
    public static let thinking = TranscriptBlock(role: .working, entryId: botTailEntryId)
    public static let subagents = TranscriptBlock(role: .working, entryId: botTailEntryId)

    func with(role: Role) -> TranscriptBlock {
        TranscriptBlock(role: role, entryId: entryId, taskId: taskId, speaker: speaker, isPost: isPost, isMarkdownChunk: isMarkdownChunk)
    }

    /// 标记为回复正文的 Markdown 分片
    func withMarkdownChunk() -> TranscriptBlock {
        TranscriptBlock(role: role, entryId: entryId, taskId: taskId, speaker: speaker, isPost: isPost, isMarkdownChunk: true)
    }
}

/// 对话流块间距的唯一来源（Mac 与 iOS 共用）：内容块零内边距，相邻块间距对半分给上行下外补与下行上外补，尾行与列表首尾由同一组函数给出外补
public enum TranscriptSpacing {
    private typealias Gap = DS.TranscriptGap

    /// 相邻两块间距分半：上块下外补取上半
    public static func splitTop(_ gap: CGFloat) -> CGFloat { gap / 2 }

    /// 相邻两块间距分半：下块上外补取下半（奇数时余数给下半，总和恒等于原间距）
    public static func splitBottom(_ gap: CGFloat) -> CGFloat { gap - gap / 2 }

    /// 两块之间的距离。Mac 操作栏计入后一段间距：正文→栏为 0，栏→下一块为原间距减去栏高
    public static func gap(_ previous: TranscriptBlock, _ next: TranscriptBlock) -> CGFloat {
        if previous.role == .actionBar {
            return max(0, gap(previous.with(role: .reply), next) - DS.Control.replyActionSize)
        }
        if next.role == .actionBar { return 0 }
        return tier(previous, next)
    }

    /// 尾行顶部留白：前面没有块时是列表顶部留白；紧跟在对话行后时取间距上半，跟在尾行后时取整段间距
    public static func topPadding(after previous: TranscriptBlock?, for block: TranscriptBlock) -> CGFloat {
        guard let previous else { return Gap.listTop }
        let distance = gap(previous, block)
        return previous.role == .working ? distance : splitTop(distance)
    }

    /// 列表底部留白：最后一块是 Mac 操作栏时同样计入栏高
    public static func listBottomInset(after last: TranscriptBlock?) -> CGFloat {
        guard let last, last.role == .actionBar else { return Gap.listBottom }
        return max(0, Gap.listBottom - DS.Control.replyActionSize)
    }

    private static func tier(_ a: TranscriptBlock, _ b: TranscriptBlock) -> CGFloat {
        if a.role == .divider || b.role == .divider { return Gap.divider }
        // 同一条回复被切成的相邻 Markdown 续块：间距与原生 Markdown 内部段落间距严格一致，视觉零接缝
        if a.isMarkdownChunk, b.isMarkdownChunk, let entry = a.entryId, entry == b.entryId {
            return MarkdownCache.blockSpacing
        }
        if let entry = a.entryId, entry == b.entryId { return Gap.block }
        let sameTask = a.taskId != nil && a.taskId == b.taskId
        switch (a.role, b.role) {
        case (.user, .user):
            return a.speaker == b.speaker ? Gap.sameSpeaker : Gap.speakerChange
        case (.user, .notice):
            // 失败 / 停止状态行紧贴所属任务的最后一条用户消息
            return sameTask ? Gap.sameSpeaker : Gap.speakerChange
        case (.reply, .working):
            return a.isPost ? Gap.sameSpeaker : Gap.speakerChange
        case (.reply, .reply):
            guard sameTask else { return Gap.speakerChange }
            return a.isPost ? Gap.afterPost : Gap.sameSpeaker
        default:
            return Gap.speakerChange
        }
    }
}
