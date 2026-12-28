import Foundation
import LuluBotClient
import LuluBotCore
import LuluBotKit

/// 各会话的对话模型缓存（Mac 与 iOS 共用）：按会话细粒度隔离，事件写入镜像后只重算受影响的会话；
/// 主窗口、独立窗口与再次进入同一会话都复用同一份后台预编译数据
@MainActor
public final class ConversationModels {
    /// 进入项目主页时单次最多纯数据预编译的开放会话条数（按项目主页展示顺序取前几条，避免模型缓存无上限膨胀）
    public static let projectPrewarmLimit = 5

    private let mirror: EngineMirror
    private let remoteFiles: RemoteFiles
    private let prewarmScope = UUID().uuidString
    private var models: [String: BotConversationModel] = [:]
    /// 当前排版字号（语言或字号变化时让预编译缓存失效）
    private var chatFontSize: ChatFontSize
    /// 回复下方是否常驻操作栏（Mac 是，iOS 改为长按菜单）
    private let showsReplyActions: Bool
    /// 更早历史加载器（由各端接到 server 的 taskHistory 请求）
    public var earlierHistoryLoader: (@MainActor (String, String?, Int) async -> TaskHistoryPage?)? {
        didSet {
            for model in models.values { model.earlierHistoryLoader = earlierHistoryLoader }
        }
    }

    public init(mirror: EngineMirror, remoteFiles: RemoteFiles, chatFontSize: ChatFontSize, showsReplyActions: Bool) {
        self.mirror = mirror
        self.remoteFiles = remoteFiles
        self.chatFontSize = chatFontSize
        self.showsReplyActions = showsReplyActions
        prewarm(mirror.railIds)
    }

    /// 是否已为指定会话建好模型（供预编译策略单测核对）
    func hasModel(for conversationId: String) -> Bool {
        models[conversationId] != nil
    }

    public func model(for conversationId: String) -> BotConversationModel {
        if let existing = models[conversationId] { return existing }
        // 远程时文件在 server 上，视为存在、用到时再下载（按当前连接的 RemoteFiles 实例隔离）
        let remoteFiles = self.remoteFiles
        let mirror = self.mirror
        let model = BotConversationModel(
            botId: conversationId,
            fileExists: { remoteFiles.fileExists($0) },
            homeDirectory: { remoteFiles.homeDirectory },
            showsReplyActions: showsReplyActions,
            artifactMetaProvider: { [weak mirror] id in mirror?.artifact(id: id) }
        )
        model.invalidateLocalizedCache(chatFontSize: chatFontSize)
        model.update(tasks: mirror.tasks(for: conversationId))
        model.update(surfaces: mirror.surfaces(for: conversationId))
        model.update(runtimeStatus: mirror.threadStatuses[conversationId])
        model.earlierHistoryLoader = earlierHistoryLoader
        models[conversationId] = model
        return model
    }

    /// 只建好各会话的对话模型（纯数据预编译，不预建 A2UI 卡片控制器）
    public func prewarmData(_ conversationIds: [String]) {
        for id in conversationIds { _ = model(for: id) }
    }

    /// 提前建好各会话的模型与卡片控制器：第一次进入会话时已是正式内容，初次定位到底部才准（同再次进入）
    public func prewarm(_ conversationIds: [String]) {
        prewarmData(conversationIds)
        let surfaces = conversationIds.flatMap { mirror.surfaces(for: $0) }
        A2UISurfaceControllerCache.prewarm(surfaces, scope: prewarmScope)
    }

    /// 进入项目主页或项目开放会话集合变化时，纯数据预编译展示顺序最前的开放会话（上限 `projectPrewarmLimit`）；
    /// 未拿到首份快照时跳过，保持首次任务载入判定不变式
    public func prewarmProject(_ projectId: String) {
        guard mirror.hasLoadedSnapshot else { return }
        let ids = Array(mirror.projectHomeRows(projectId: projectId).prefix(Self.projectPrewarmLimit)).map(\.id)
        prewarmData(ids)
    }

    /// 镜像变化后同步到各会话（自动为新会话预编译，每个模型只在自己的数据变化时重算）
    public func apply(_ event: EngineEvent) {
        switch event {
        case .bots, .threads, .threadsSnapshot:
            pruneClosedOrDeletedConversationModels()
            // 首次快照中 .bots/.threads 先于 .tasks 到达，此时尚未载入历史任务；
            // 若提前以空任务创建模型，会消耗掉首次加载标记，紧随其后的 .tasks 会把历史最后一条回复误判为新回复到达
            if mirror.hasLoadedSnapshot {
                prewarm(mirror.railIds)
            }
        case .tasks:
            prewarm(mirror.railIds)
            for (id, model) in models { model.update(tasks: mirror.tasks(for: id)) }
        case .tasksChanged(let delta):
            // 有删除时不知道原属哪个会话，全部刷新；否则只刷新改动涉及的会话
            let affected = delta.removedIds.isEmpty ? Set(delta.upserted.map(\.conversationId)) : Set(models.keys)
            for id in affected { models[id]?.update(tasks: mirror.tasks(for: id)) }
        case .taskSteps(let updated):
            models[updated.conversationId]?.update(tasks: mirror.tasks(for: updated.conversationId))
        case .surfaces:
            for (id, model) in models { model.update(surfaces: mirror.surfaces(for: id)) }
            A2UISurfaceControllerCache.prewarm(mirror.railIds.flatMap { mirror.surfaces(for: $0) }, scope: prewarmScope)
        case .threadStatuses:
            for (id, model) in models { model.update(runtimeStatus: mirror.threadStatuses[id]) }
        case .artifacts:
            // 制品元数据变化/删除：让受影响对话的预编译与行高缓存失效（未引用变化的条目直接复用）
            for model in models.values { model.refreshArtifacts() }
        default:
            break
        }
    }

    /// 清理已关闭/已删除会话的模型缓存；保留开放会话、Bot 主会话与本地草稿会话
    private func pruneClosedOrDeletedConversationModels() {
        var liveIDs = Set<String>()
        liveIDs.formUnion(mirror.threads.map(\.id))
        liveIDs.formUnion(mirror.bots.map(\.id))
        liveIDs.formUnion(mirror.railIds)
        liveIDs.formUnion(mirror.draftThreads.keys)
        for id in models.keys where !liveIDs.contains(id) {
            models.removeValue(forKey: id)
        }
    }

    /// 语言、字号（含系统字号）变化：按新字号重建预编译内容
    public func invalidateRendering(chatFontSize: ChatFontSize) {
        self.chatFontSize = chatFontSize
        for model in models.values { model.invalidateLocalizedCache(chatFontSize: chatFontSize) }
    }
}


extension ConversationModels: ServerConversationModels {}
