import Foundation

/// 主应用（.regular，进程序坞）与独立菜单栏 Helper（.accessory，LSUIElement）之间的跨进程通信协议。
/// 独立 Helper 始终运行在 .accessory 策略下，确保 macOS 全屏 Space 中菜单栏图标 100% 显示并可点击展开。
public enum MenuBarIPC {
    /// Helper → 主应用：用户点击菜单项后的动作指令
    public static let actionNotificationName = "com.maskzh.LuluBot.menubar.action"
    /// 主应用 → Helper：活跃任务、未读数、会话状态或语言/快捷键变更时的同步通知
    public static let stateNotificationName = "com.maskzh.LuluBot.menubar.state"

    /// 顶部状态栏小鹿图标的视觉形态（保持单色模板，右下角像素点表示工作中；未读总数展示在图标右侧）
    public enum StatusIconMode: String, Codable, Equatable, Sendable {
        case idle
        case working

        /// 按是否有活跃任务决定小鹿图标是否展示右下角工作点
        public static func resolve(hasActiveTasks: Bool) -> StatusIconMode {
            hasActiveTasks ? .working : .idle
        }
    }

    /// 菜单栏未读数字展示上限（超过显示 99+）
    public static let maxDisplayedUnreadCount = 99

    /// 格式化顶部菜单栏图标右侧的未读总数文本（0 时返回空串）
    public static func unreadTitle(for totalUnread: Int) -> String {
        guard totalUnread > 0 else { return "" }
        return totalUnread > maxDisplayedUnreadCount ? "\(maxDisplayedUnreadCount)+" : "\(totalUnread)"
    }

    /// 菜单栏会话头像描述（用于单聊 Bot 与群聊成员拼图的跨进程传递）
    public struct AvatarDescriptor: Codable, Equatable, Sendable {
        public let name: String
        public let avatar: String?

        public init(name: String, avatar: String? = nil) {
            self.name = name
            self.avatar = avatar
        }

        /// 是否使用内置鹿鹿角色头像
        public var usesLuluAvatar: Bool {
            avatar == Bot.luluAvatar
        }
    }

    /// 菜单栏下拉列表中的单个会话条目（单聊 Bot 与群聊统一建模，按侧栏顺序排列）
    public struct ConversationItem: Codable, Equatable, Sendable, Identifiable {
        /// 群聊拼图头像最多携带的成员数量（与 `GroupAvatar` 一致）
        public static let maxGroupAvatarMembers = 4

        public let id: String
        public let name: String
        public let isGroup: Bool
        /// 单聊 Bot 的头像标识（内置鹿鹿标识、本地图片路径或 emoji；为空时渲染首字）
        public let avatar: String?
        /// 群聊成员头像列表（最多 4 位，单聊为空数组）
        public let memberAvatars: [AvatarDescriptor]
        public let unreadCount: Int
        public let hotKey: HotKeyCombo?
        /// 工作状态副标题（如「工作中 · 执行 git push」），空闲或离线时为 nil
        public let activity: String?

        public init(
            id: String,
            name: String,
            isGroup: Bool,
            avatar: String? = nil,
            memberAvatars: [AvatarDescriptor] = [],
            unreadCount: Int,
            hotKey: HotKeyCombo? = nil,
            activity: String? = nil
        ) {
            self.id = id
            self.name = name
            self.isGroup = isGroup
            self.avatar = avatar
            self.memberAvatars = Array(memberAvatars.prefix(Self.maxGroupAvatarMembers))
            self.unreadCount = unreadCount
            self.hotKey = hotKey
            self.activity = activity
        }

        /// 副标题里当前动作最多保留的字符数（菜单宽度有限，超出截断）
        static let activityMessageLimit = 40

        /// 由 Bot 的展示状态生成菜单副标题：工作中带上当前动作，等待确认单独标出，其余状态不显示
        public static func activityText(for status: BotRuntimeStatus) -> String? {
            switch status.state {
            case .working:
                var message = status.message?.split(whereSeparator: \.isNewline).first.map(String.init)?
                    .trimmingCharacters(in: .whitespaces) ?? ""
                if message.count > activityMessageLimit { message = String(message.prefix(activityMessageLimit)) + "…" }
                return message.isEmpty ? status.state.title : "\(status.state.title) · \(message)"
            case .blocked:
                return status.state.title
            case .idle, .running, .offline:
                return nil
            }
        }

        /// 单聊头像描述（用于统一头像渲染管线）
        public var singleAvatar: AvatarDescriptor {
            AvatarDescriptor(name: name, avatar: avatar)
        }
    }

    /// 主应用 → Helper 的结构化状态同步载荷
    public struct StatePayload: Codable, Equatable, Sendable {
        public let hasActiveTasks: Bool
        public let totalUnread: Int
        public let conversations: [ConversationItem]

        public init(hasActiveTasks: Bool, totalUnread: Int, conversations: [ConversationItem]) {
            self.hasActiveTasks = hasActiveTasks
            self.totalUnread = totalUnread
            self.conversations = conversations
        }
    }

    /// 动作指令负载
    public enum Action: Equatable, Sendable {
        case openChat
        /// 打开指定会话（单聊 Bot id 或群聊 id）的独立窗口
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

    /// 编码主应用 → Helper 的 JSON 状态载荷
    public static func encodeState(_ payload: StatePayload) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(payload) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// 解码主应用 → Helper 的 JSON 状态载荷
    public static func decodeState(from payload: String) -> StatePayload? {
        guard let data = payload.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(StatePayload.self, from: data)
    }
}
