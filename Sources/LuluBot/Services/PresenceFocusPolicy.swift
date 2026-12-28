import Foundation
import LuluBotClient

/// 前台活跃与焦点会话的唯一判定规则（纯逻辑，便于 Swift Testing 覆盖）
enum PresenceFocusPolicy {
    /// 应上报给 server 的存在感状态
    struct State: Equatable {
        /// 是否处于前台活跃态（决定是否抑制 Bark 推送）
        let isActive: Bool
        /// 当前聚焦的会话（非活跃时恒为 nil）
        let focusedConversation: ConversationRef?
    }

    /// 综合应用激活态、锁屏/息屏、可见窗口、关键窗口归属与候选焦点会话，收敛为唯一存在感状态
    static func resolve(
        appIsActive: Bool,
        screenLockedOrAsleep: Bool,
        hasVisibleWindow: Bool,
        keyWindowIsOwned: Bool,
        focusedCandidate: ConversationRef?
    ) -> State {
        let active = !screenLockedOrAsleep && hasVisibleWindow && (appIsActive || keyWindowIsOwned)
        return State(isActive: active, focusedConversation: active ? focusedCandidate : nil)
    }

    /// 沿 `sheetParent ?? parent` 递归解析关键窗口的宿主窗口（原生 Sheet 挂在 sheetParent，子窗口挂在 parent）
    static func hostWindow<Window: AnyObject>(
        _ window: Window,
        sheetParent: (Window) -> Window?,
        parent: (Window) -> Window?
    ) -> Window {
        var current = window
        while let next = sheetParent(current) ?? parent(current) {
            current = next
        }
        return current
    }
}
