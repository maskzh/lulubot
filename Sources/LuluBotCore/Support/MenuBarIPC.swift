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
    /// 本机服务器保留标识（与客户端 `ServerIdentifier.local` 同值）
    public static let localServerId = "local"

    /// 顶部菜单栏小鹿是否展示工作点：有进行中任务，或下拉列表里有会话 / 项目处于工作中 / 待处理
    public static func hasActiveWork(
        activeTaskCount: Int,
        conversations: [ConversationItem],
        projects: [ProjectItem] = []
    ) -> Bool {
        activeTaskCount > 0 || conversations.contains { $0.activity != nil } || projects.contains { $0.activity != nil }
    }

    /// 格式化顶部菜单栏图标右侧的未读总数文本（0 时返回空串）
    public static func unreadTitle(for totalUnread: Int) -> String {
        guard totalUnread > 0 else { return "" }
        return totalUnread > maxDisplayedUnreadCount ? "\(maxDisplayedUnreadCount)+" : "\(totalUnread)"
    }

    /// 菜单栏会话头像描述（用于 Bot 头像的跨进程传递）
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

    /// 菜单栏下拉列表中的单个会话条目（按侧栏顺序排列）
    public struct ConversationItem: Codable, Equatable, Sendable, Identifiable {
        public let id: String
        /// 所属服务器的规范化标识（旧数据缺省时按本机处理）
        public let serverId: String?
        public let name: String
        /// Bot 的头像标识（内置鹿鹿标识、本地图片路径或 emoji；为空时渲染首字）
        public let avatar: String?
        public let unreadCount: Int
        public let hotKey: HotKeyCombo?
        /// 工作状态标记（「工作中」「待处理」），显示在未读数的位置；空闲或离线时为 nil
        public let activity: String?

        public init(
            id: String,
            serverId: String? = nil,
            name: String,
            avatar: String? = nil,
            unreadCount: Int,
            hotKey: HotKeyCombo? = nil,
            activity: String? = nil
        ) {
            self.id = id
            self.serverId = serverId
            self.name = name
            self.avatar = avatar
            self.unreadCount = unreadCount
            self.hotKey = hotKey
            self.activity = activity
        }

        /// 由 Bot 的展示状态生成状态标记：工作中、等待确认（待处理），其余状态不显示
        public static func activityText(for status: BotRuntimeStatus) -> String? {
            switch status.state {
            case .working: return L("工作中", "Working")
            case .blocked: return L("待处理", "Needs Action")
            case .idle, .running, .offline: return nil
            }
        }

        /// Bot 头像描述（用于统一头像渲染管线）
        public var singleAvatar: AvatarDescriptor {
            AvatarDescriptor(name: name, avatar: avatar)
        }
    }

    /// 菜单栏下拉列表中的单个活跃项目条目
    public struct ProjectItem: Codable, Equatable, Sendable, Identifiable {
        /// 项目 id
        public let id: String
        /// 所属服务器的规范化标识（旧数据缺省时按本机处理）
        public let serverId: String?
        public let name: String
        public let unreadCount: Int
        /// 项目状态标记（「待处理」「工作中」），空闲或离线时为 nil
        public let activity: String?
        /// 项目负责人头像（项目图标右下角角标；旧数据缺省时只画首字方块）
        public let lead: AvatarDescriptor?

        public init(
            id: String,
            serverId: String? = nil,
            name: String,
            unreadCount: Int,
            activity: String? = nil,
            lead: AvatarDescriptor? = nil
        ) {
            self.id = id
            self.serverId = serverId
            self.name = name
            self.unreadCount = unreadCount
            self.activity = activity
            self.lead = lead
        }

        /// 由项目汇总派生状态标记：有等你确认 → 待处理，否则有工作中 → 工作中，其余不显示
        public static func activityText(hasWaitingConfirmation: Bool, workingCount: Int) -> String? {
            if hasWaitingConfirmation { return L("待处理", "Needs Action") }
            if workingCount > 0 { return L("工作中", "Working") }
            return nil
        }
    }

    /// 主应用 → Helper 的结构化状态同步载荷
    public struct StatePayload: Codable, Equatable, Sendable {
        public let hasActiveTasks: Bool
        public let totalUnread: Int
        public let conversations: [ConversationItem]
        /// 活跃项目列表（旧版载荷缺省时为空）
        public let projects: [ProjectItem]
        /// 界面语言（Helper 据此本地化菜单文案）
        public let language: AppLanguage
        /// 主窗口全局快捷键（Helper 菜单显示用，含默认快捷键）
        public let quickEntryHotKey: HotKeyCombo?
        /// 点开 Bot / 项目时默认打开的窗口（旧版载荷缺省时按主窗口处理）
        public let openTarget: NotificationOpenTarget

        private enum CodingKeys: String, CodingKey {
            case hasActiveTasks, totalUnread, conversations, projects, language, quickEntryHotKey, openTarget
        }

        public init(
            hasActiveTasks: Bool,
            totalUnread: Int,
            conversations: [ConversationItem],
            projects: [ProjectItem] = [],
            language: AppLanguage,
            quickEntryHotKey: HotKeyCombo?,
            openTarget: NotificationOpenTarget = .mainWindow
        ) {
            self.hasActiveTasks = hasActiveTasks
            self.totalUnread = totalUnread
            self.conversations = conversations
            self.projects = projects
            self.language = language
            self.quickEntryHotKey = quickEntryHotKey
            self.openTarget = openTarget
        }

        /// 兼容旧版载荷：缺少 `projects` 字段时按空数组解码，缺少 `openTarget` 时按主窗口解码
        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            hasActiveTasks = try container.decode(Bool.self, forKey: .hasActiveTasks)
            totalUnread = try container.decode(Int.self, forKey: .totalUnread)
            conversations = try container.decode([ConversationItem].self, forKey: .conversations)
            projects = try container.decodeIfPresent([ProjectItem].self, forKey: .projects) ?? []
            language = try container.decode(AppLanguage.self, forKey: .language)
            quickEntryHotKey = try container.decodeIfPresent(HotKeyCombo.self, forKey: .quickEntryHotKey)
            openTarget = try container.decodeIfPresent(NotificationOpenTarget.self, forKey: .openTarget) ?? .mainWindow
        }
    }

    /// 动作指令负载
    public enum Action: Equatable, Sendable {
        case openChat
        /// 打开指定服务器的会话（默认话题 / Bot id）独立窗口
        case openConversation(serverId: String, id: String)
        /// 打开指定服务器的项目独立窗口
        case openProject(serverId: String, id: String)
        case openSettings
        case quitCompletely

        private static let openChatRaw = "open-chat"
        private static let openSettingsRaw = "open-settings"
        private static let quitCompletelyRaw = "quit-completely"
        private static let openConversationPrefix = "open-conversation:"
        /// 打开项目动作前缀
        private static let openProjectPrefix = "open-project:"
        /// 服务器标识与会话 id 的分隔符
        private static let payloadSeparator: Character = "|"

        public var rawPayload: String {
            switch self {
            case .openChat: return Self.openChatRaw
            case .openConversation(let serverId, let id):
                return "\(Self.openConversationPrefix)\(serverId)\(Self.payloadSeparator)\(id)"
            case .openProject(let serverId, let id):
                return "\(Self.openProjectPrefix)\(serverId)\(Self.payloadSeparator)\(id)"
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
            } else if rawPayload.hasPrefix(Self.openConversationPrefix) {
                guard let (serverId, id) = Self.parseServerPayload(rawPayload, prefix: Self.openConversationPrefix) else { return nil }
                self = .openConversation(serverId: serverId, id: id)
            } else if rawPayload.hasPrefix(Self.openProjectPrefix) {
                guard let (serverId, id) = Self.parseServerPayload(rawPayload, prefix: Self.openProjectPrefix) else { return nil }
                self = .openProject(serverId: serverId, id: id)
            } else {
                return nil
            }
        }

        /// 解析「前缀 + serverId|id」形式的动作负载，任一段为空时返回 nil
        private static func parseServerPayload(_ payload: String, prefix: String) -> (String, String)? {
            let rest = payload.dropFirst(prefix.count)
            guard let separator = rest.firstIndex(of: payloadSeparator) else { return nil }
            let serverId = String(rest[..<separator])
            let id = String(rest[rest.index(after: separator)...])
            guard !serverId.isEmpty, !id.isEmpty else { return nil }
            return (serverId, id)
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
