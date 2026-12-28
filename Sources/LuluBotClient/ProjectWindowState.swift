import Foundation
import LuluBotCore
import Observation

/// 项目独立窗口的隔离状态（不污染主窗口 `mainNavigation`）：持有项目引用、当前选中会话与窗口级隔离键
@MainActor
@Observable
public final class ProjectWindowState {
    /// 项目独立窗口隔离键前缀（置顶集合、快捷键触发计数与输入框聚焦修订号共用）
    public static let windowKeyPrefix = "project|"

    /// 独立窗口所属项目（跨服引用）
    public let projectRef: ProjectHomeRef
    /// 当前选中的会话 id（可为本地懒创建草稿会话）
    public private(set) var selectedThreadId: String?
    /// 本窗口发起且尚未转正的草稿会话 id（切换会话 / 关闭窗口时清理）
    @ObservationIgnored private var ownedDraftIds: Set<String> = []

    public init(projectRef: ProjectHomeRef, initialThreadId: String? = nil) {
        self.projectRef = projectRef
        selectedThreadId = initialThreadId
    }

    /// 窗口隔离键（置顶、快捷键与聚焦修订号按此键隔离）
    public var windowKey: String { Self.windowKey(for: projectRef) }

    /// 构造项目独立窗口隔离键
    public static func windowKey(for projectRef: ProjectHomeRef) -> String {
        "\(windowKeyPrefix)\(projectRef.compositeKey)"
    }

    /// 是否为项目独立窗口隔离键
    public static func isProjectWindowKey(_ key: String) -> Bool {
        key.hasPrefix(windowKeyPrefix)
    }

    /// 当前选中的跨服会话引用
    public var selectedConversationRef: ConversationRef? {
        selectedThreadId.map { ConversationRef(serverId: projectRef.serverId, conversationId: $0) }
    }

    /// 按引擎镜像校准选中会话：
    /// - 项目不存在时清空选中并丢弃未发送草稿；
    /// - 当前选中已关闭 / 删除时顺延到首条开放会话（无则 nil）；
    /// - 尚未选中时自动选中 `projectHomeRows` 首条开放会话（无则 nil）
    public func sync(with mirror: EngineMirror, session: EngineSession?) {
        ownedDraftIds = ownedDraftIds.filter { mirror.isDraftThread($0) }
        guard mirror.project(id: projectRef.projectId) != nil else {
            markProjectUnavailable(session: session)
            return
        }
        if let id = selectedThreadId {
            if isAvailableThread(id, in: mirror) { return }
            selectThread(nil, session: session)
        }
        let first = mirror.projectHomeRows(projectId: projectRef.projectId).first?.id
        if first != selectedThreadId {
            selectedThreadId = first
        }
    }

    /// 项目或所属服务器已不存在：清空选中并丢弃本窗口未发送草稿
    public func markProjectUnavailable(session: EngineSession?) {
        discardOwnedDrafts(session: session)
        selectedThreadId = nil
    }

    /// 切换选中会话：离开本窗口的未发送草稿时清理该草稿
    public func selectThread(_ threadId: String?, session: EngineSession?) {
        guard threadId != selectedThreadId else { return }
        if let previous = selectedThreadId, ownedDraftIds.remove(previous) != nil {
            session?.discardDraftThread(threadId: previous)
        }
        selectedThreadId = threadId
    }

    /// 接管本窗口新发起的懒创建草稿会话并选中
    public func adoptDraft(_ draft: BotThread, session: EngineSession?) {
        selectThread(draft.id, session: session)
        ownedDraftIds.insert(draft.id)
    }

    /// 懒创建草稿首次发送转正：只更新正在查看该草稿的窗口
    public func handleDraftPromoted(draftId: String, threadId: String) {
        ownedDraftIds.remove(draftId)
        if selectedThreadId == draftId {
            selectedThreadId = threadId
        }
    }

    /// 关闭独立窗口：清理本窗口全部未发送草稿，若正查看草稿则清空选中待重开时重新校准
    public func close(session: EngineSession?) {
        let closesSelectedDraft = selectedThreadId.map { ownedDraftIds.contains($0) } ?? false
        discardOwnedDrafts(session: session)
        if closesSelectedDraft || selectedThreadId.map({ session?.mirror.isDraftThread($0) ?? false }) == true {
            selectedThreadId = nil
        }
    }

    /// 丢弃本窗口发起的未发送草稿（已进入发送中的草稿由 session 侧保护，不强制丢弃）
    private func discardOwnedDrafts(session: EngineSession?) {
        let drafts = ownedDraftIds
        ownedDraftIds.removeAll()
        guard let session else { return }
        for id in drafts {
            session.discardDraftThread(threadId: id)
        }
    }

    /// 会话是否仍在本项目中可用（草稿或开放的非系统后台会话）
    private func isAvailableThread(_ id: String, in mirror: EngineMirror) -> Bool {
        if let draft = mirror.draftThreads[id] {
            return draft.projectId == projectRef.projectId
        }
        guard let thread = mirror.threads.first(where: { $0.id == id }) else { return false }
        return thread.projectId == projectRef.projectId && thread.isOpen && !thread.isSystemBackground
    }
}
