import AppIntents
import LuluBotClient
import LuluBotCore
import Observation

/// 可在控制中心等系统入口里选择的话题，列表取自共享存储
struct ConversationEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Bot"
    static let defaultQuery = ConversationQuery()

    /// 跨服务器复合唯一标识（与 `ConversationShortcut.shortcutKey` 一致）
    let id: String
    /// 所属服务器内的会话 ID
    let conversationId: String
    let name: String
    let avatar: Data?
    /// 所属服务器的规范化标识；旧版本分享入口为 nil
    let serverId: String?

    init(_ shortcut: ConversationShortcut) {
        id = shortcut.shortcutKey
        conversationId = shortcut.id
        name = shortcut.name
        avatar = shortcut.avatar
        serverId = shortcut.serverId
    }

    var displayRepresentation: DisplayRepresentation {
        let subtitle: LocalizedStringResource? = if SharedStore.serverProfiles.count > 1,
            let serverId, !serverId.isEmpty {
            "\(ServerProfile.displayTitle(for: serverId, profiles: SharedStore.serverProfiles))"
        } else {
            nil
        }
        return DisplayRepresentation(
            title: "\(name)",
            subtitle: subtitle,
            image: avatar.map { DisplayRepresentation.Image(data: $0) }
        )
    }
}

struct ConversationQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [ConversationEntity] {
        SharedStore.conversations()
            .filter { identifiers.contains($0.shortcutKey) || identifiers.contains($0.id) }
            .map(ConversationEntity.init)
    }

    func suggestedEntities() async throws -> [ConversationEntity] {
        SharedStore.conversations().map(ConversationEntity.init)
    }
}

/// 打开 App 并进入选定会话（控制中心控件的配置与动作）
struct OpenConversationIntent: ControlConfigurationIntent {
    static let title: LocalizedStringResource = "打开 Bot"
    static let description = IntentDescription("打开 Lulu Bot 并进入选定 Bot 的对话")
    static let openAppWhenRun = true

    @Parameter(title: "Bot")
    var conversation: ConversationEntity?

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult {
        if let conversation {
            NavigationRequest.shared.target = .conversation(
                ConversationRef(
                    serverId: conversation.serverId ?? "",
                    conversationId: conversation.conversationId
                ),
                projectId: nil
            )
        }
        return .result()
    }
}

/// 统一导航目标：会话跳转（可选带项目上下文）或项目主页跳转
enum NavigationRequestTarget: Equatable {
    /// 打开会话；`projectId` 非空时按项目会话规范三层栈路由
    case conversation(ConversationRef, projectId: String?)
    /// 直达项目主页
    case project(ProjectHomeRef)
}

/// 系统入口（控制中心 / 通知 / 应用内横幅 / 深链）请求打开的导航目标，App 收到后跳转并清空
@MainActor
@Observable
final class NavigationRequest {
    static let shared = NavigationRequest()
    /// 请求打开的跨服会话或项目主页目标
    var target: NavigationRequestTarget?
}
