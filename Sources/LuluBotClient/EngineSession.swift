import Foundation
import LuluBotCore
import LuluBotKit
import Observation

/// 到 lulubot-server 的一条连接会话：持有客户端，把快照与事件写进镜像，记录远程连接状态（Mac 与 iOS 共用）
@MainActor
@Observable
public final class EngineSession {
    public let mirror = EngineMirror()
    /// 各会话的输入草稿（换 server 时保留）
    public let drafts: ComposerDrafts
    /// 本连接专属的远程文件下载与缓存管理器（每连接独立隔离，不跨服共享）
    public let remoteFiles: RemoteFiles
    @ObservationIgnored public private(set) var client: EngineClient
    /// 是否连接远程 server
    public private(set) var isRemote = false
    /// 远程连接状态（nil 为连接中或本机）
    public private(set) var remoteConnected: Bool?
    /// 远程握手被拒的原因
    public private(set) var remoteRejection: String?
    /// 轻提示（操作失败、server 推来的提示），赋值后自动消失；直接赋值的是本机操作提示，视为全局提示
    public var toast: String? {
        didSet {
            toastConversationId = nil
            scheduleToastDismiss()
        }
    }
    /// 当前提示所属话题 id，nil 为与会话无关的全局提示
    public private(set) var toastConversationId: String?
    @ObservationIgnored private var toastDismissTask: Task<Void, Never>?
    /// 应用内通知横幅（如新回复提醒），与轻提示分开显示，按自身停留时长自动消失
    public private(set) var notice: InAppNotice?
    @ObservationIgnored private var noticeDismissTask: Task<Void, Never>?
    /// 正在发送草稿的会话（期间禁用发送按钮，防止重复发送）
    public private(set) var sendingConversationIds: Set<String> = []
    /// 正在识别语音的会话（期间输入框显示「识别中…」且不可编辑）
    public internal(set) var transcribingConversationIds: Set<String> = []
    /// 正在拉取已关闭话题分页的项目（防止重复并发请求）
    public internal(set) var loadingClosedThreads: Set<String> = []
    /// 懒创建草稿发出首条消息并成功创建真实话题时回调（draftId → 真实话题），供两端替换导航页
    @ObservationIgnored public var onDraftThreadCreated: ((_ draftId: String, _ thread: BotThread) -> Void)?
    /// 测试用请求拦截器（nil 时走真实 EngineClient）
    @ObservationIgnored var requestInterceptor: ((EngineRequest) async throws -> EngineReply)?

    /// 提示自动消失的时长
    private static let toastDuration: Duration = .seconds(2.6)
    /// 数据变化后最多每隔这么久写一次本地缓存（回复流式更新时不频繁写盘）
    private static let cacheSaveInterval: Duration = .seconds(5)
    /// 本地缓存（nil 为不缓存，如分享扩展）
    @ObservationIgnored private let cache: SnapshotCache?
    @ObservationIgnored private var cacheSaveTask: Task<Void, Never>?
    /// 客户端最新期望上报的存在感状态（重连后自动补报）
    @ObservationIgnored private var desiredPresence: ClientPresencePayload?
    /// 当前连接已成功/已发出的存在感状态（用于去重，断连时清空）
    @ObservationIgnored private var lastReportedPresence: ClientPresencePayload?
    /// 串行上报存在感的进行中任务（保证请求按序发出并收敛到最新状态）
    @ObservationIgnored private var presenceTask: Task<Void, Never>?
    /// 存在感上报代次，避免旧任务结束时清掉新任务引用
    @ObservationIgnored private var presenceRunId = 0

    /// 事件写入镜像后回调（changed：镜像是否变化；通知、提示类事件恒为 false）；快照按事件拆开逐个回调
    @ObservationIgnored public var onEvent: ((EngineEvent, _ changed: Bool) -> Void)?
    /// 握手完成并进入可发请求状态时回调（即使 remoteConnected 在 pause 期间未切回 false 也会触发）
    @ObservationIgnored public var onConnected: (() -> Void)?
    /// 首份快照（含本地缓存恢复）加载完成并标记已加载后回调
    @ObservationIgnored public var onSnapshotLoaded: (() -> Void)?
    /// 执行 server 转来的 Mac 系统能力调用（仅 Mac App）
    @ObservationIgnored public var onInvoke: ((SystemActionRequest) async -> SystemActionResponse)?

    /// 当前连接是否真正就绪可发请求（排除 pause 后 remoteConnected 仍为 true 但底层连接已断开的分裂态）
    public var isConnectionReady: Bool {
        (!isRemote || remoteConnected == true) && client.isReady
    }

    public init(
        client: EngineClient,
        cache: SnapshotCache? = nil,
        draftStore: DraftStore? = nil,
        remoteFiles: RemoteFiles = RemoteFiles()
    ) {
        self.client = client
        self.cache = cache
        self.remoteFiles = remoteFiles
        self.drafts = ComposerDrafts(store: draftStore, endpoint: client.endpoint)
        mentionCatalog = { [unowned mirror] in mirror.mentionCatalog(for: $0) }
    }

    /// 开始连接（回调设置好之后调用）
    public func start() {
        attach(client)
    }

    /// 主动重连并同步：远程连接先切为连接中（nil）以反馈状态检查，立即重连并按事件位置补发（补不上自动拉快照）；
    /// 已被服务端拒绝的连接不再自动重连，避免抹掉拒绝原因并卡死在转圈态
    public func reconnect() {
        guard remoteRejection == nil else { return }
        if isRemote {
            remoteConnected = nil
        }
        client.reconnect()
    }

    /// 换一个 server：断开旧连接，等新快照到达前保留旧镜像
    public func replaceClient(_ next: EngineClient) {
        client.stop()
        client = next
        mirror.hasLoadedSnapshot = false
        attach(next)
    }

    @discardableResult
    public func request(_ request: EngineRequest) async throws -> EngineReply {
        if let requestInterceptor { return try await requestInterceptor(request) }
        return try await client.request(request)
    }

    /// 发出不需要结果的操作，失败时提示（Mac 与 iOS 的所有按钮操作都走这里）
    public func perform(_ request: EngineRequest) {
        Task { [weak self] in
            do {
                try await self?.request(request)
            } catch {
                self?.toast = error.localizedDescription
            }
        }
    }

    /// 静默上报客户端前后台活跃与聚焦会话状态（自动去重；连接未就绪或断线重连后自动补发，失败不弹 toast）
    public func updatePresence(_ presence: ClientPresencePayload) {
        desiredPresence = presence
        sendPresenceIfNeeded(force: false)
    }

    private func sendPresenceIfNeeded(force: Bool) {
        guard let presence = desiredPresence else { return }
        guard client.isReady else { return }
        if force {
            presenceTask?.cancel()
            presenceTask = nil
            presenceRunId += 1
            lastReportedPresence = nil
        }
        guard lastReportedPresence != presence else { return }
        guard presenceTask == nil else { return }
        presenceRunId += 1
        let runId = presenceRunId
        presenceTask = Task { [weak self] in
            await self?.runPresenceLoop(runId: runId)
        }
    }

    /// 按序串行上报存在感：每轮取最新期望状态，失败回退去重记录以便后续触发重试
    private func runPresenceLoop(runId: Int) async {
        defer {
            if presenceRunId == runId { presenceTask = nil }
        }
        while let presence = desiredPresence, presence != lastReportedPresence, client.isReady, !Task.isCancelled {
            lastReportedPresence = presence
            do {
                _ = try await request(.updateClientPresence(
                    platform: presence.platform,
                    isActive: presence.isActive,
                    focusedConversationId: presence.focusedConversationId
                ))
            } catch {
                if lastReportedPresence == presence { lastReportedPresence = nil }
                // 期间已有新状态则继续收敛，否则等待下次触发避免原地死循环
                if desiredPresence == presence || Task.isCancelled { break }
            }
        }
    }

    /// 将指定会话标为已读（Mac 与 iOS 共用）：先乐观更新本地镜像再同步给 server
    public func markRead(conversationId: String, at date: Date? = nil) {
        let targetDate = date ?? mirror.latestUnreadEventDate(for: conversationId) ?? Date()
        guard mirror.markReadLocally(conversationId: conversationId, at: targetDate) else { return }
        perform(.markRead(threadId: conversationId, at: targetDate))
    }

    /// 将指定会话手动标为未读（Mac 与 iOS 共用）：先乐观回退本地镜像再同步给 server
    public func markUnread(conversationId: String) {
        guard mirror.markUnreadLocally(conversationId: conversationId) else { return }
        perform(.markUnread(threadId: conversationId))
    }

    /// 新建 Bot（`.createBot` / `.createLead`），成功时返回它，失败时提示
    public func createBot(_ request: EngineRequest) async -> Bot? {
        do {
            if case .bot(let bot) = try await self.request(request) { return bot }
        } catch {
            toast = L("创建失败：\(error.localizedDescription)", "Failed to create: \(error.localizedDescription)")
        }
        return nil
    }

    /// 立即执行定时任务
    public func runScheduleNow(_ schedule: BotSchedule) {
        perform(.runScheduleNow(schedule))
    }

    /// 切换定时任务启用 / 暂停状态
    public func toggleScheduleEnabled(_ schedule: BotSchedule) {
        perform(.toggleScheduleEnabled(schedule))
    }

    /// 删除定时任务
    public func deleteSchedule(_ schedule: BotSchedule) {
        perform(.deleteSchedule(schedule))
    }

    /// 新建话题并返回应选中的话题 ID；当前已是没有消息的非默认话题时停留当前并返回它，非活跃项目话题不允许新建
    public func startNewThread(botId: String, fromThreadId: String?, projectId: String? = nil) async -> String? {
        if let fromThreadId {
            guard mirror.shouldStartNewThread(from: fromThreadId) else { return fromThreadId }
        }
        if let projectId, mirror.project(id: projectId)?.status != .active { return nil }
        return await createThread(botId: botId, projectId: projectId)?.id
    }

    /// 新建话题，成功时返回它，失败时提示
    public func createThread(botId: String, title: String? = nil, targetDir: String? = nil, projectId: String? = nil) async -> BotThread? {
        do {
            if case .thread(let thread) = try await request(.createThread(botId: botId, title: title, targetDir: targetDir, projectId: projectId)) {
                return thread
            }
        } catch {
            toast = L("新建会话失败：\(error.localizedDescription)", "Failed to create session: \(error.localizedDescription)")
        }
        return nil
    }

    /// 重命名话题，成功时返回更新后的话题，失败时提示
    public func renameThread(threadId: String, title: String) async -> BotThread? {
        do {
            if case .thread(let thread) = try await request(.renameThread(threadId: threadId, title: title)) {
                mirror.apply(.threads(ThreadDelta(upserted: [thread], removedIds: [])))
                return thread
            }
        } catch {
            toast = L("重命名失败：\(error.localizedDescription)", "Failed to rename: \(error.localizedDescription)")
        }
        return nil
    }

    /// 关闭话题，成功时返回关闭后的话题，失败时提示
    public func closeThread(threadId: String) async -> BotThread? {
        do {
            if case .thread(let thread) = try await request(.closeThread(threadId: threadId)) {
                if let projectId = thread.projectId {
                    mirror.recordClosedThread(thread, projectId: projectId)
                }
                return thread
            }
        } catch {
            toast = L("关闭会话失败：\(error.localizedDescription)", "Failed to close session: \(error.localizedDescription)")
        }
        return nil
    }

    /// 发送会话草稿：没有内容时提示，发送中不重复发送，失败时提示并保留草稿；返回是否成功发出
    /// - 懒创建草稿话题：发出首条消息时才 `createThread`，随后把草稿迁到真实话题再发送
    /// - 已关闭项目话题：先 `reopenThread` 重新打开，成功后再发送
    /// - Parameter sendNow: 立即发送（单聊有进行中任务时补键催促 Agent 立刻处理）
    @discardableResult
    public func submitDraft(to target: ChatTarget, sendNow: Bool = false) async -> Bool {
        guard !sendingConversationIds.contains(target.id) else { return false }
        guard drafts.hasContent(for: target.id) else {
            toast = L("请输入指令或附加内容", "Enter a message or attach content")
            return false
        }
        if mirror.isDraftThread(target.id) {
            return await submitDraftFromLazyDraft(target: target, sendNow: sendNow)
        }
        // 上传附件与请求前统一校验目标话题可写：开放话题要求所属项目为 active；已关闭话题仅活跃项目中可自动重开
        guard let thread = mirror.thread(id: target.id) ?? (mirror.threads.isEmpty ? target.thread : nil) else {
            toast = L("会话已只读或已关闭，无法发送", "This session is read-only or closed")
            return false
        }
        let canReopenClosed: Bool = {
            guard !thread.isOpen, !thread.isDefault, !thread.isSystemBackground,
                  let projectId = thread.projectId else { return false }
            return mirror.project(id: projectId)?.status == .active
        }()
        guard canReopenClosed || (thread.isOpen && mirror.isThreadWritable(thread)) else {
            toast = L("会话已只读或已关闭，无法发送", "This session is read-only or closed")
            return false
        }
        sendingConversationIds.insert(target.id)
        defer { sendingConversationIds.remove(target.id) }
        do {
            var sendTarget = target
            if !thread.isOpen {
                guard let reopened = await reopenThread(threadId: target.id) else { return false }
                sendTarget = ChatTarget(bot: target.bot, thread: reopened)
            }
            try await sendDraft(to: sendTarget, mentionCatalog: mentionCatalog(sendTarget), sendNow: sendNow)
            return true
        } catch {
            toast = L("发送失败：\(error.localizedDescription)", "Failed to send: \(error.localizedDescription)")
            return false
        }
    }

    /// 懒创建草稿发出首条消息：创建真实话题 → 迁移草稿 → 发送；创建失败保留草稿与草稿页
    private func submitDraftFromLazyDraft(target: ChatTarget, sendNow: Bool) async -> Bool {
        guard let thread = mirror.thread(id: target.id),
              let projectId = thread.projectId,
              mirror.project(id: projectId)?.status == .active else {
            toast = L("会话已只读或已关闭，无法发送", "This session is read-only or closed")
            return false
        }
        sendingConversationIds.insert(target.id)
        defer { sendingConversationIds.remove(target.id) }
        guard let created = await createThread(botId: target.bot.id, projectId: projectId) else { return false }
        mirror.apply(.threads(ThreadDelta(upserted: [created], removedIds: [])))
        drafts.moveDraft(from: target.id, to: created.id)
        mirror.discardDraftThread(id: target.id)
        onDraftThreadCreated?(target.id, created)
        let realTarget = ChatTarget(bot: target.bot, thread: created)
        sendingConversationIds.insert(created.id)
        defer { sendingConversationIds.remove(created.id) }
        do {
            try await sendDraft(to: realTarget, mentionCatalog: mentionCatalog(realTarget), sendNow: sendNow)
            return true
        } catch {
            toast = L("发送失败：\(error.localizedDescription)", "Failed to send: \(error.localizedDescription)")
            return false
        }
    }

    /// 话题 @ 目录（Mac 用本机扫描到的 Bot 专属技能，iOS 用共享技能）
    @ObservationIgnored public var mentionCatalog: (ChatTarget) -> [MentionItem] = { _ in [] }

    /// 显示一条提示；conversationId 不为空时只在打开着该会话的页面上显示
    public func showToast(_ message: String, conversationId: String?) {
        toast = message
        toastConversationId = conversationId
    }

    /// 打开着 conversationId 的页面上应显示的提示：全局提示照常显示，会话提示只在打开的正是该会话时显示
    public func toast(visibleIn conversationId: String?) -> String? {
        guard let toast else { return nil }
        return toastConversationId == nil || toastConversationId == conversationId ? toast : nil
    }

    /// 显示应用内通知（替换当前通知），停留 notice.duration 后自动消失
    public func showNotice(_ notice: InAppNotice) {
        self.notice = notice
        noticeDismissTask?.cancel()
        noticeDismissTask = Task { [weak self] in
            try? await Task.sleep(for: notice.duration)
            guard !Task.isCancelled, self?.notice?.id == notice.id else { return }
            self?.notice = nil
        }
    }

    /// 立即收起应用内通知
    public func dismissNotice() {
        noticeDismissTask?.cancel()
        notice = nil
    }

    /// 打开着 conversationId 的页面上应显示的通知：所属会话正开着时不显示
    public func notice(visibleIn conversationId: String?) -> InAppNotice? {
        guard let notice, notice.conversationId == nil || notice.conversationId != conversationId else { return nil }
        return notice
    }

    private func scheduleToastDismiss() {
        toastDismissTask?.cancel()
        guard let message = toast else { return }
        toastDismissTask = Task { [weak self] in
            try? await Task.sleep(for: Self.toastDuration)
            guard !Task.isCancelled, self?.toast == message else { return }
            self?.toast = nil
        }
    }

    /// 立即写本地缓存（App 进入后台时调用）
    public func saveCache() {
        drafts.flushPersistence()
        cacheSaveTask?.cancel()
        cacheSaveTask = nil
        guard let cache, mirror.hasLoadedSnapshot, let cursor = client.eventCursor else { return }
        var snapshot = mirror.snapshot()
        snapshot.homeDirectory = remoteFiles.homeDirectory
        let entry = SnapshotCache.Entry(snapshot: snapshot, cursor: cursor)
        let endpoint = client.endpoint
        Task.detached(priority: .utility) { cache.save(entry, for: endpoint) }
    }

    /// 数据变化后过一会儿写缓存，期间的变化合并成一次
    private func scheduleCacheSave() {
        guard cache != nil, cacheSaveTask == nil else { return }
        cacheSaveTask = Task { [weak self] in
            try? await Task.sleep(for: Self.cacheSaveInterval)
            guard !Task.isCancelled else { return }
            self?.saveCache()
        }
    }

    /// 连接前先载入这台 server 的缓存：列表立即可见；仅当缓存格式版本一致且包含完整能力字段时才按事件位置增量补发，
    /// 否则不设 resume 游标，连接后自动拉一次全量快照补齐新增字段（避免升级后漏同步 isRexInstalled、serverSettings 等字段）
    private func restoreCache(for client: EngineClient) {
        guard let entry = cache?.load(for: client.endpoint) else { return }
        applyFullSnapshot(entry.snapshot)
        mirror.hasLoadedSnapshot = true
        onSnapshotLoaded?()
        if entry.schemaVersion == SnapshotCache.currentSchemaVersion, entry.snapshot.hasCompleteCapabilityFields {
            client.resume(from: entry.cursor)
        }
    }

    private func attach(_ client: EngineClient) {
        restoreCache(for: client)
        isRemote = client.endpoint.isRemote
        // 远程时文件在 server 上，按需下载；本机直接读
        remoteFiles.reset(client: isRemote ? client : nil)
        remoteConnected = nil
        remoteRejection = nil
        client.onRejected = { [weak self] reason in
            self?.remoteRejection = reason
            self?.remoteConnected = false
        }
        client.onConnectionChange = { [weak self] connected in
            guard let self else { return }
            if self.isRemote { self.remoteConnected = connected }
            if connected {
                self.sendPresenceIfNeeded(force: true)
                self.onConnected?()
            } else {
                self.presenceTask?.cancel()
                self.presenceTask = nil
                self.presenceRunId += 1
                self.lastReportedPresence = nil
            }
        }
        client.onSnapshot = { [weak self] snapshot in
            guard let self else { return }
            self.applyFullSnapshot(snapshot)
            self.mirror.hasLoadedSnapshot = true
            self.onSnapshotLoaded?()
        }
        client.onEvent = { [weak self] event in self?.handle(event) }
        client.onInvoke = { [weak self] request in
            await self?.onInvoke?(request)
                ?? SystemActionResponse(id: request.id, ok: false, output: "该客户端不提供 Mac 系统能力")
        }
        client.start()
    }

    /// 缓存回放与服务端全量快照共用入口：threads 按快照整表替换，其余事件照常走增量路径
    private func applyFullSnapshot(_ snapshot: EngineSnapshot) {
        // 先恢复主目录：补发不带快照，回复附件要按它展开 ~
        remoteFiles.homeDirectory = snapshot.homeDirectory
        for event in snapshot.events {
            handle(event)
        }
    }

    private func handle(_ event: EngineEvent) {
        switch event {
        case .toast(let message, let conversationId):
            showToast(message, conversationId: conversationId)
        case .tasks(let tasks):
            remoteFiles.claimPendingUploads(in: tasks)
        case .tasksChanged(let delta):
            remoteFiles.claimPendingUploads(in: delta.upserted)
        default:
            break
        }
        let changed = mirror.apply(event)
        if changed { scheduleCacheSave() }
        onEvent?(event, changed)
    }
}
