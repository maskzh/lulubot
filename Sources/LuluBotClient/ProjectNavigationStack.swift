import Foundation

/// iOS 项目导航栈纯规则（与界面解耦，便于单测）：
/// 项目聊天页紧邻下层恒为该项目进展页，栈根恒为当前 Tab 根页。
public enum ProjectNavigationStack {
    /// 推入项目会话后的目标栈：栈顶已是同项目进展页时直接追加会话；
    /// 栈中已有同项目进展页时截到该进展页后追加会话；否则构造 `[根页, 进展页, 会话]`
    public static func stackForProjectConversation<E>(
        _ conversation: E,
        current: [E],
        root: E,
        newProgress: @autoclosure () -> E,
        matchesProgress: (E) -> Bool
    ) -> [E] {
        if let top = current.last, matchesProgress(top) {
            return current + [conversation]
        }
        if let index = current.firstIndex(where: matchesProgress) {
            return Array(current.prefix(through: index)) + [conversation]
        }
        return [root, newProgress(), conversation]
    }

    /// 切换话题时仅替换栈顶会话，保留其下的进展页
    public static func replacingTop<E>(in stack: [E], with conversation: E) -> [E] {
        guard !stack.isEmpty else { return [conversation] }
        var next = stack
        next[next.count - 1] = conversation
        return next
    }
}
