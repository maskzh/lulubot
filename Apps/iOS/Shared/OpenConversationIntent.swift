import AppIntents
import Observation

/// 可在控制中心等系统入口里选择的会话（Bot 或群聊），列表取自共享存储
struct ConversationEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Bot"
    static let defaultQuery = ConversationQuery()

    let id: String
    let name: String
    let avatar: Data?

    init(_ shortcut: ConversationShortcut) {
        id = shortcut.id
        name = shortcut.name
        avatar = shortcut.avatar
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", image: avatar.map { DisplayRepresentation.Image(data: $0) })
    }
}

struct ConversationQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [ConversationEntity] {
        SharedStore.conversations().filter { identifiers.contains($0.id) }.map(ConversationEntity.init)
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
        if let conversation { NavigationRequest.shared.conversationId = conversation.id }
        return .result()
    }
}

/// 系统入口（控制中心）请求打开的会话，App 的会话列表收到后跳转并清空
@MainActor
@Observable
final class NavigationRequest {
    static let shared = NavigationRequest()
    var conversationId: String?
}
