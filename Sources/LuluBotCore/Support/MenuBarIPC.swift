import Foundation

/// 主应用（.regular，进程序坞）与独立菜单栏 Helper（.accessory，LSUIElement）之间的跨进程通信协议。
/// 独立 Helper 始终运行在 .accessory 策略下，确保 macOS 全屏 Space 中菜单栏图标 100% 显示并可点击展开。
public enum MenuBarIPC {
    /// Helper → 主应用：用户点击菜单项后的动作指令
    public static let actionNotificationName = "com.maskzh.LuluBot.menubar.action"
    /// 主应用 → Helper：活跃任务数或语言/快捷键配置变更时的同步通知
    public static let stateNotificationName = "com.maskzh.LuluBot.menubar.state"

    /// 动作指令负载
    public enum Action: Equatable, Sendable {
        case openChat
        case openBot(id: String)
        case openSettings
        case quitCompletely

        private static let openChatRaw = "open-chat"
        private static let openSettingsRaw = "open-settings"
        private static let quitCompletelyRaw = "quit-completely"
        private static let openBotPrefix = "open-bot:"

        public var rawPayload: String {
            switch self {
            case .openChat: return Self.openChatRaw
            case .openBot(let id): return "\(Self.openBotPrefix)\(id)"
            case .openSettings: return Self.openSettingsRaw
            case .quitCompletely: return Self.quitCompletelyRaw
            }
        }

        public init?(rawPayload: String) {
            if rawPayload == Self.openChatRaw {
                self = .openChat
            } else if rawPayload == Self.openSettingsRaw {
                self = .openSettings
            } else if rawPayload == Self.quitCompletelyRaw {
                self = .quitCompletely
            } else if rawPayload.hasPrefix(Self.openBotPrefix) {
                let id = String(rawPayload.dropFirst(Self.openBotPrefix.count))
                guard !id.isEmpty else { return nil }
                self = .openBot(id: id)
            } else {
                return nil
            }
        }
    }

    /// 主应用 → Helper 的轻量状态负载（"active:1" / "active:0"）
    public static func encodeState(hasActiveTasks: Bool) -> String {
        hasActiveTasks ? "active:1" : "active:0"
    }

    public static func decodeHasActiveTasks(from payload: String) -> Bool? {
        switch payload {
        case "active:1": return true
        case "active:0": return false
        default: return nil
        }
    }
}
