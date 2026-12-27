import LuluBotCore

/// server 转来的 open_in_rex 目标会话解析结果
public enum OpenInRexTarget: Equatable, Sendable {
    /// 已启动的目标会话终端
    case terminal(threadId: String, terminalName: String)
    /// 找不到目标会话或会话尚未启动
    case sessionNotStarted
}

extension EngineMirror {
    /// 解析 open_in_rex 的目标会话：优先按 threadId 查找，缺省回退 Bot 默认主会话；只认可属于该 Bot 且已启动的终端
    public func openInRexTarget(for bot: Bot, threadId: String?) -> OpenInRexTarget {
        let thread: BotThread?
        if let target = threadId?.trimmingCharacters(in: .whitespacesAndNewlines), !target.isEmpty {
            thread = self.thread(id: target)
        } else {
            thread = defaultThread(for: bot) ?? self.thread(id: bot.id)
        }
        guard let thread, thread.botId == bot.id, let terminalName = thread.terminalName else {
            return .sessionNotStarted
        }
        return .terminal(threadId: thread.id, terminalName: terminalName)
    }
}
