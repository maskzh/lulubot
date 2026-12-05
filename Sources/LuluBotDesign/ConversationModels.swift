import LuluBotClient
import LuluBotCore
import LuluBotKit

/// 各会话的对话模型缓存（Mac 与 iOS 共用）：按会话细粒度隔离，事件写入镜像后只重算受影响的会话；
/// 主窗口、独立窗口与再次进入同一会话都复用同一份后台预编译数据
@MainActor
public final class ConversationModels {
    private let mirror: EngineMirror
    private var models: [String: BotConversationModel] = [:]
    /// 当前排版字号（语言或字号变化时让预编译缓存失效）
    private var chatFontSize: ChatFontSize
    /// 回复下方是否常驻操作栏（Mac 是，iOS 改为长按菜单）
    private let showsReplyActions: Bool

    public init(mirror: EngineMirror, chatFontSize: ChatFontSize, showsReplyActions: Bool) {
        self.mirror = mirror
        self.chatFontSize = chatFontSize
        self.showsReplyActions = showsReplyActions
    }

    public func model(for conversationId: String) -> BotConversationModel {
        if let existing = models[conversationId] { return existing }
        // 远程时文件在 server 上，视为存在、用到时再下载
        let model = BotConversationModel(botId: conversationId, fileExists: RemoteFiles.exists, showsReplyActions: showsReplyActions)
        model.invalidateLocalizedCache(chatFontSize: chatFontSize)
        model.update(tasks: mirror.tasks(for: conversationId))
        model.update(surfaces: mirror.surfaces(for: conversationId))
        models[conversationId] = model
        return model
    }

    /// 镜像变化后同步到已打开过的会话（每个模型只在自己的数据变化时重算）
    public func apply(_ event: EngineEvent) {
        switch event {
        case .tasks:
            for (id, model) in models { model.update(tasks: mirror.tasks(for: id)) }
        case .taskSteps(let updated):
            models[updated.conversationId]?.update(tasks: mirror.tasks(for: updated.conversationId))
        case .surfaces:
            for (id, model) in models { model.update(surfaces: mirror.surfaces(for: id)) }
        default:
            break
        }
    }

    /// 语言、字号（含系统字号）变化：按新字号重建预编译内容
    public func invalidateRendering(chatFontSize: ChatFontSize) {
        self.chatFontSize = chatFontSize
        for model in models.values { model.invalidateLocalizedCache(chatFontSize: chatFontSize) }
    }
}
