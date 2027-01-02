import Foundation
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import LuluBotKit
import Observation
import UserNotifications

/// iOS 端状态：多台远程服务器地址与连接池；业务状态、操作、提示与草稿全部在共享的 `EngineSession`
@MainActor
@Observable
final class MobileState {
    /// 已保存的服务器配置列表（与连接池顺序一致）
    private(set) var profiles: [ServerProfile]
    /// 尚未加入连接列表的已发现服务器的自定义图标（加入连接时写入对应 profile）
    private var pendingServerIcons: [String: ServerIcon] = [:]
    /// 尚未加入连接列表的已发现服务器的自定义展示名（加入连接时写入对应 profile）
    private var pendingServerDisplayNames: [String: String] = [:]
    /// 客户端本地偏好（存本机 UserDefaults）
    private(set) var clientPreferences: ClientPreferences
    /// 客户端本地偏好存取
    @ObservationIgnored let preferencesStore: ClientPreferencesStore
    /// 多服务器连接池（单台时等价于原先的单连接）
    @ObservationIgnored let pool: ServerConnectionPool<ConversationModels>
    /// 内置 Tailscale（一直开启，连 tailnet 地址走 App 自带的节点）
    let tailnet = BuiltInTailnet()
    /// 按连接隔离的前后台重连决策状态机（避免一台离线副服拖累全部健康连接频繁重连）
    @ObservationIgnored private var resumeCoordinators: [String: ForegroundResumeCoordinator] = [:]
    /// 是否真正退到过后台（仅回前台首次恢复时重置 tailnet 转发口，避免下拉通知中心误伤健康连接）
    @ObservationIgnored private var needsTailnetResume = false
    /// 场景是否处于前台活跃状态（仅前台活跃且授权通知时同步桌面角标）
    @ObservationIgnored private var isSceneActive = true
    /// 上一次已同步到系统的 App 图标角标数（避免重复写系统通知中心）
    @ObservationIgnored private var lastSyncedBadgeCount: Int?
    /// 连接或快照尚未就绪时暂存的 `lulubot://open` 深链目标，就绪后自动跳转
    @ObservationIgnored private var pendingDeepLink: ConversationDeepLink.Target?
    /// 当前暂存深链是否已尝试拉取项目已关闭会话（每个目标只尝试一次）
    @ObservationIgnored private var pendingDeepLinkClosedLookupAttempted = false
    /// 当前暂存深链是否正在拉取项目已关闭会话
    @ObservationIgnored private var pendingDeepLinkClosedLookupInFlight = false

    /// 导航栈里最上层的聊天页所属会话（含以其为底弹出的详情 Sheet），用于只显示该会话的提示；
    /// 同时记下最近打开的会话，分享内容优先落到这里
    var visibleConversation: ConversationRef? {
        didSet {
            guard visibleConversation != oldValue else { return }
            if let visibleConversation {
                SharedStore.lastConversationRef = visibleConversation
            }
            syncPresenceForAll()
        }
    }

    /// 已选定的服务器地址列表（与连接池顺序一致）
    var addresses: [String] { profiles.map(\.address) }

    /// 当前全部服务器连接（按用户选择顺序）
    var connections: [ServerConnection<ConversationModels>] { pool.connections }

    /// 所有连接未读数之和
    var totalUnreadCount: Int { pool.totalUnreadCount }

    /// 连接就绪 / 快照加载状态签名（驱动分享队列与界面刷新观察）
    var connectionReadinessSignature: String {
        connections.map { connection in
            let connected = String(describing: connection.session.remoteConnected)
            return "\(connection.id)|\(connected)|\(connection.session.mirror.hasLoadedSnapshot)"
        }.joined(separator: ",")
    }

    /// 已加载快照的服务器 id 列表（用于列表调试入口与快捷方式同步观察）
    var snapshotLoadedServerIds: [String] {
        connections.filter { $0.session.mirror.hasLoadedSnapshot }.map(\.id)
    }

    /// 各连接开放话题复合键与快照状态签名（驱动导航容器在增删话题时同步预热与清理缓存）
    var railSignature: String {
        connections.map { connection in
            let mirror = connection.session.mirror
            let openKeys = mirror.threads.map {
                ConversationRef(serverId: connection.id, conversationId: $0.id).compositeKey
            }.sorted()
            return "\(connection.id):\(mirror.hasLoadedSnapshot):\(openKeys.joined(separator: ","))"
        }.joined(separator: ";")
    }

    /// 解析 `地址:端口`（端口可省略），无效时返回 nil
    static func endpoint(for address: String) -> EngineEndpoint? {
        ServerIdentifier.endpoint(for: address)
    }

    init() {
        #if DEBUG
        let debugServers = ProcessInfo.processInfo.environment["LULUBOT_DEBUG_SERVERS"]?
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty } ?? []
        let stored: [ServerProfile] = if !debugServers.isEmpty {
            debugServers.map { ServerProfile(id: $0, address: $0, icon: .laptop) }
        } else {
            SharedStore.serverProfiles
        }
        #else
        let stored = SharedStore.serverProfiles
        #endif
        let cleaned = ServerProfile.normalized(stored)
        profiles = cleaned
        if cleaned != stored {
            SharedStore.serverProfiles = cleaned
        }
        let store = ClientPreferencesStore()
        preferencesStore = store
        let prefs = store.load()
        clientPreferences = prefs
        L10n.preferredLanguage = prefs.language
        pool = ServerConnectionPool<ConversationModels>(
            clientKind: .mobile,
            cache: .standard,
            draftStore: .standard,
            chatFontSize: ChatFontSize.mobile,
            showsReplyActions: false
        )
        bindRemoteMedia()
        pool.onEvent = { [weak self] serverId, event, changed in
            guard let self else { return }
            if changed { self.syncAppBadgeIfAuthorized() }
            self.handleNotification(serverId: serverId, event: event)
        }
        pool.onConnected = { [weak self] serverId in
            guard let self else { return }
            self.syncPresence(for: serverId)
            self.applyPendingShares()
            self.applyPendingDeepLink()
        }
        pool.onSnapshotLoaded = { [weak self] _ in
            guard let self else { return }
            ConversationShortcuts.save(connections: self.connections)
            self.applyPendingShares()
            self.applyPendingDeepLink()
        }
        // 节点刚上线时立即重连不健康的连接，不等重连退避；还没选过服务端时顺带查找一次（只找到一台就自动选上）
        tailnet.onRunning = { [weak self] in
            guard let self else { return }
            self.pool.reconnectUnhealthy()
            if self.addresses.isEmpty { Task { await self.tailnet.discover() } }
        }
        tailnet.onDiscovered = { [weak self] servers in
            guard let self,
                  self.addresses.isEmpty,
                  let server = TailnetPeer.autoSelected(from: servers, currentAddress: "") else { return }
            self.updateAddresses([server.dnsName])
        }
        pool.sync(addresses: addresses)
        syncPresenceForAll()
    }

    /// 规范化并去重地址列表：过滤空白、无效地址与重复项，保持输入顺序
    private static func normalizedAddresses(_ raw: [String]) -> [String] {
        var result: [String] = []
        var seen: Set<String> = []
        for item in raw {
            let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, endpoint(for: trimmed) != nil else { continue }
            let id = ServerIdentifier.normalize(trimmed)
            guard seen.insert(id).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }

    /// 某地址是否已选中连接
    func isSelected(_ address: String) -> Bool {
        let id = ServerIdentifier.normalize(address)
        return addresses.contains { ServerIdentifier.normalize($0) == id }
    }

    /// 按地址取对应连接（未选中或无效时返回 nil）
    func connection(for address: String) -> ServerConnection<ConversationModels>? {
        pool.connection(for: address)
    }

    /// 保存地址列表并增量同步连接；返回是否已更新
    @discardableResult
    func updateAddresses(_ next: [String]) -> Bool {
        let cleaned = Self.normalizedAddresses(next)
        let existingById = Dictionary(profiles.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let nextProfiles = cleaned.map { address -> ServerProfile in
            let id = ServerIdentifier.normalize(address)
            if var existing = existingById[id] {
                existing.address = address
                return existing
            }
            return ServerProfile(
                id: id,
                address: address,
                icon: pendingServerIcons[id] ?? ServerIcon.defaultIcon(for: nil, address: address),
                displayName: pendingServerDisplayNames[id]
            )
        }
        let nextIds = Set(nextProfiles.map(\.id))
        pendingServerIcons = pendingServerIcons.filter { !nextIds.contains($0.key) }
        pendingServerDisplayNames = pendingServerDisplayNames.filter { !nextIds.contains($0.key) }
        let removedConnections = pool.connections.filter { !nextIds.contains($0.id) }
        SharedStore.serverProfiles = nextProfiles
        profiles = nextProfiles
        pool.sync(addresses: nextProfiles.map(\.address))
        for connection in removedConnections {
            ServerCacheCleanup.purge(for: connection.endpoint)
        }
        let activeIds = Set(connections.map(\.id))
        resumeCoordinators = resumeCoordinators.filter { activeIds.contains($0.key) }
        if let visible = visibleConversation, !activeIds.contains(visible.serverId) {
            visibleConversation = nil
        }
        ConversationShortcuts.save(connections: connections)
        syncPresenceForAll()
        return true
    }

    /// 轻点服务器行切换勾选：未选中则加入连接，已选中则断开并移除
    @discardableResult
    func toggleAddress(_ address: String) -> Bool {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.endpoint(for: trimmed) != nil else { return false }
        let id = ServerIdentifier.normalize(trimmed)
        if isSelected(trimmed) {
            return updateAddresses(addresses.filter { ServerIdentifier.normalize($0) != id })
        }
        return updateAddresses(addresses + [trimmed])
    }

    /// 读取某台服务器的展示图标（已保存的取配置图标，未保存时按系统与地址自动推断）
    func icon(for address: String, os: String? = nil) -> ServerIcon {
        let id = ServerIdentifier.normalize(address)
        if let profile = profiles.first(where: { $0.id == id }) { return profile.icon }
        if let pending = pendingServerIcons[id] { return pending }
        let peerOS = os ?? tailnet.peers.first { ServerIdentifier.normalize($0.dnsName) == id }?.os
        return ServerIcon.defaultIcon(for: peerOS, address: address)
    }

    /// 读取某台服务器的展示名称：自定义名优先，否则回退默认名；支持传 serverId 或地址
    func serverTitle(for idOrAddress: String) -> String {
        let id = ServerIdentifier.normalize(idOrAddress)
        let address = profiles.first(where: { $0.id == id })?.address ?? idOrAddress
        return ServerProfile.displayTitle(
            for: id,
            address: address,
            profiles: profiles,
            pendingDisplayName: pendingServerDisplayNames[id]
        )
    }

    /// 某台服务器是否设置了自定义展示名
    func hasCustomDisplayName(for idOrAddress: String) -> Bool {
        let id = ServerIdentifier.normalize(idOrAddress)
        let address = profiles.first(where: { $0.id == id })?.address ?? idOrAddress
        let raw = profiles.first(where: { $0.id == id })?.displayName ?? pendingServerDisplayNames[id]
        return ServerProfile.normalizedDisplayName(raw, address: address) != nil
    }

    /// 更新并持久化某台服务器的自定义展示名；留空或填回默认名时还原为 nil，未加入连接的服务器暂存待加入时写入
    func setDisplayName(_ name: String, for idOrAddress: String) {
        let id = ServerIdentifier.normalize(idOrAddress)
        guard !id.isEmpty else { return }
        let address = profiles.first(where: { $0.id == id })?.address ?? idOrAddress
        let normalized = ServerProfile.normalizedDisplayName(name, address: address)
        if let index = profiles.firstIndex(where: { $0.id == id }) {
            profiles[index].displayName = normalized
            SharedStore.serverProfiles = profiles
        } else if let normalized {
            pendingServerDisplayNames[id] = normalized
        } else {
            pendingServerDisplayNames.removeValue(forKey: id)
        }
    }

    /// 更新并持久化某台服务器的展示图标
    func setIcon(_ icon: ServerIcon, for address: String) {
        let id = ServerIdentifier.normalize(address)
        guard !id.isEmpty else { return }
        if let index = profiles.firstIndex(where: { $0.id == id }) {
            profiles[index].icon = icon
            SharedStore.serverProfiles = profiles
        } else {
            pendingServerIcons[id] = icon
        }
    }

    /// 移除一台已保存服务器（离线服务器左滑删除）
    func removeAddress(_ address: String) {
        let id = ServerIdentifier.normalize(address)
        updateAddresses(addresses.filter { ServerIdentifier.normalize($0) != id })
    }

    /// 切换项目列表排序方式并持久化到本地偏好
    func setProjectSortOrder(_ order: ListSortOrder) {
        guard clientPreferences.projectSortOrder != order else { return }
        var updated = clientPreferences
        updated.projectSortOrder = order
        clientPreferences = updated
        preferencesStore.save(updated)
    }

    /// 按字段路径更新单个本地偏好（列表排序与筛选共用）
    func setClientPreference<Value>(_ keyPath: WritableKeyPath<ClientPreferences, Value>, _ value: Value) {
        var updated = clientPreferences
        updated[keyPath: keyPath] = value
        clientPreferences = updated
        preferencesStore.save(updated)
    }

    /// 切换制品列表排序方式并持久化到本地偏好
    func setArtifactSortOrder(_ order: ArtifactSortOrder) {
        guard clientPreferences.artifactSortOrder != order else { return }
        var updated = clientPreferences
        updated.artifactSortOrder = order
        clientPreferences = updated
        preferencesStore.save(updated)
    }

    /// 收到 `willEnterForegroundNotification`：按各连接独立状态机决定重连，仅回前台时重置一次 tailnet 转发口
    func handleWillEnterForeground() {
        var targets: [ServerConnection<ConversationModels>] = []
        for connection in connections {
            let shouldResume = resumeCoordinators[connection.id, default: ForegroundResumeCoordinator()]
                .handleWillEnterForeground(
                    isConnectionHealthy: connection.isConnectionReady,
                    hasInFlightSend: connection.hasInFlightSend
                )
            if shouldResume && connection.session.remoteRejection == nil {
                targets.append(connection)
            }
        }
        guard !targets.isEmpty else { return }
        if needsTailnetResume {
            needsTailnetResume = false
            tailnet.resume()
        }
        for connection in targets { connection.reconnect() }
    }

    /// 退到后台：落盘缓存并安静挂起全部连接，更新分享推荐
    func handleDidEnterBackground() {
        isSceneActive = false
        syncPresenceForAll()
        needsTailnetResume = true
        for connection in connections {
            resumeCoordinators[connection.id, default: ForegroundResumeCoordinator()].handleDidEnterBackground()
        }
        ConversationShortcuts.save(connections: connections)
        pool.pauseAll()
    }

    /// 场景进入 `.inactive`
    func handleDidBecomeInactive() {
        isSceneActive = false
        syncPresenceForAll()
        for connection in connections {
            resumeCoordinators[connection.id, default: ForegroundResumeCoordinator()].handleDidBecomeInactive()
        }
    }

    /// 场景进入 `.active`：按各连接独立状态机决定重连，避免一台离线服拖累全局频繁重置转发口
    func handleDidBecomeActive() {
        isSceneActive = true
        syncPresenceForAll()
        var targets: [ServerConnection<ConversationModels>] = []
        for connection in connections {
            let shouldResume = resumeCoordinators[connection.id, default: ForegroundResumeCoordinator()]
                .handleDidBecomeActive(
                    isConnectionHealthy: connection.isConnectionReady,
                    isDisconnected: connection.session.remoteConnected == false && connection.session.remoteRejection == nil,
                    hasInFlightSend: connection.hasInFlightSend
                )
            if shouldResume && connection.session.remoteRejection == nil {
                targets.append(connection)
            }
        }
        if !targets.isEmpty {
            if needsTailnetResume {
                needsTailnetResume = false
                tailnet.resume()
            }
            for connection in targets { connection.reconnect() }
        } else {
            applyPendingShares()
        }
        syncAppBadgeIfAuthorized()
    }

    /// 本次进程是否已向系统请求过通知权限（未决定状态只提示一次，避免反复打扰）
    @ObservationIgnored private var hasRequestedNotificationAuthorization = false

    /// 前台活跃且已获通知授权时，将总未读数同步到 iOS 桌面图标角标；尚未决策时主动向系统申请一次权限
    private func syncAppBadgeIfAuthorized() {
        guard isSceneActive else { return }
        let count = totalUnreadCount
        let shouldRequest = !hasRequestedNotificationAuthorization && !connections.isEmpty
        guard lastSyncedBadgeCount != count || shouldRequest else { return }
        lastSyncedBadgeCount = count
        Task { [weak self] in
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral:
                try? await center.setBadgeCount(count)
            case .notDetermined:
                guard let self, !self.hasRequestedNotificationAuthorization else { return }
                self.hasRequestedNotificationAuthorization = true
                let granted = (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
                if granted {
                    try? await center.setBadgeCount(self.totalUnreadCount)
                }
            default:
                break
            }
        }
    }

    /// 同步全部已连接服务器的客户端存在感状态（自动去重）
    private func syncPresenceForAll() {
        for connection in connections {
            syncPresence(for: connection)
        }
    }

    /// 同步单台服务器的客户端存在感状态
    private func syncPresence(for serverId: String) {
        guard let connection = pool.connection(for: serverId) else { return }
        syncPresence(for: connection)
    }

    private func syncPresence(for connection: ServerConnection<ConversationModels>) {
        let focused = visibleConversation?.serverId == connection.id ? visibleConversation?.conversationId : nil
        connection.session.updatePresence(ClientPresencePayload(
            platform: ClientPresencePayload.iOSPlatform,
            isActive: isSceneActive,
            focusedConversationId: isSceneActive ? focused : nil
        ))
    }

    /// 收到任意通知事件时，在没打开该会话且 App 在前台的情况下弹应用内通知（新通知替换旧通知）
    private func handleNotification(serverId: String, event: EngineEvent) {
        guard case .notify(let kind, let botId, let conversationId) = event else { return }
        guard let connection = pool.connection(for: serverId) else { return }
        let targetId = conversationId ?? botId
        let visibleId = visibleConversation?.serverId == serverId ? visibleConversation?.conversationId : nil
        guard ReplyToastPolicy.shouldPresent(
            conversationId: targetId,
            visibleConversationId: visibleId,
            isForeground: isSceneActive
        ), let bot = connection.session.mirror.bots.first(where: { $0.id == botId }) else { return }
        let mirror = connection.session.mirror
        let threadTitle = targetId == botId ? nil : mirror.thread(id: targetId)?.title
        connection.session.showNotice(ReplyToastPolicy.buildNotice(
            kind: kind,
            botId: botId,
            botName: bot.name,
            threadTitle: threadTitle,
            serverId: serverId,
            conversationId: targetId
        ))
    }

    /// 处理 `lulubot://open` 深链：若已找到对应会话则立即跳转，否则暂存待连接与快照就绪后自动跳转
    func openDeepLink(_ target: ConversationDeepLink.Target) {
        pendingDeepLink = target
        pendingDeepLinkClosedLookupAttempted = false
        pendingDeepLinkClosedLookupInFlight = false
        applyPendingDeepLink()
    }

    /// 尝试消费暂存的深链目标：优先匹配开放/已缓存会话，找不到时按项目拉取一次已关闭会话，仍无则回退到项目
    func applyPendingDeepLink() {
        guard let target = pendingDeepLink else { return }
        let loaded = connections.filter { $0.session.mirror.hasLoadedSnapshot }
        guard !loaded.isEmpty else { return }

        if let conversationId = target.conversationId {
            for connection in loaded {
                guard let resolved = connection.session.mirror.target(for: conversationId) else { continue }
                finishPendingDeepLink(.conversation(
                    ConversationRef(serverId: connection.id, conversationId: resolved.id),
                    projectId: resolved.thread.projectId ?? target.projectId
                ))
                return
            }
        }

        guard let projectId = target.projectId,
              let matched = loaded.first(where: { $0.session.mirror.project(id: projectId) != nil }) else { return }
        if target.conversationId != nil {
            // 拉取已关闭会话进行中：等待完成，避免期间其他事件提前回退到项目
            if pendingDeepLinkClosedLookupInFlight { return }
            if !pendingDeepLinkClosedLookupAttempted {
                guard matched.isConnectionReady else { return }
                pendingDeepLinkClosedLookupAttempted = true
                pendingDeepLinkClosedLookupInFlight = true
                let lookupTarget = target
                Task { [weak self, weak matched] in
                    if let matched {
                        await matched.session.loadClosedThreads(projectId: projectId)
                    }
                    guard let self, self.pendingDeepLink == lookupTarget else { return }
                    self.pendingDeepLinkClosedLookupInFlight = false
                    self.applyPendingDeepLink()
                }
                return
            }
        }
        finishPendingDeepLink(.project(ProjectHomeRef(serverId: matched.id, projectId: projectId)))
    }

    /// 消费暂存深链并发出统一导航请求
    private func finishPendingDeepLink(_ destination: NavigationRequestTarget) {
        pendingDeepLink = nil
        pendingDeepLinkClosedLookupAttempted = false
        pendingDeepLinkClosedLookupInFlight = false
        NavigationRequest.shared.target = destination
    }

    /// 当前应显示的应用内通知（按 serverId 精确过滤正在查看的会话）
    var visibleNotice: InAppNotice? {
        for connection in connections {
            if let notice = visibleNotice(for: connection) { return notice }
        }
        return nil
    }

    private func visibleNotice(for connection: ServerConnection<ConversationModels>) -> InAppNotice? {
        guard let notice = connection.session.notice else { return nil }
        if let cid = notice.conversationId,
           visibleConversation?.serverId == connection.id,
           visibleConversation?.conversationId == cid { return nil }
        return notice
    }

    /// 通知横幅左侧头像用的 Bot
    func noticeBot(_ notice: InAppNotice) -> Bot? {
        let connection = resolvedConnection(serverId: notice.serverId)
        guard let botId = notice.botId else { return nil }
        return connection?.session.mirror.bots.first { $0.id == botId }
    }

    /// 通知横幅所属连接的远程文件管理器（用于加载自定义头像）
    func noticeRemoteFiles(_ notice: InAppNotice) -> RemoteFiles {
        resolvedConnection(serverId: notice.serverId)?.session.remoteFiles ?? RemoteMedia.fallbackRemoteFiles
    }

    /// 点击应用内通知：跳到所属会话并收起通知（若所属服务器已移除则只收起不误跳）
    func openNoticeConversation() {
        guard let notice = visibleNotice, let conversationId = notice.conversationId else { return }
        dismissNotice(notice)
        guard let connection = resolvedConnection(serverId: notice.serverId) else { return }
        NavigationRequest.shared.target = .conversation(
            ConversationRef(serverId: connection.id, conversationId: conversationId),
            projectId: nil
        )
    }

    /// 收起指定通知（按 serverId 精确路由）
    func dismissNotice(_ notice: InAppNotice) {
        resolvedConnection(serverId: notice.serverId)?.session.dismissNotice()
    }

    /// 收起当前可见通知
    func dismissVisibleNotice() {
        guard let notice = visibleNotice else { return }
        dismissNotice(notice)
    }

    /// 当前应显示的轻提示（按 serverId / ConversationRef 精确过滤）
    var visibleToast: String? {
        for connection in connections {
            if let toast = visibleToast(for: connection) { return toast }
        }
        return nil
    }

    private func visibleToast(for connection: ServerConnection<ConversationModels>) -> String? {
        guard let toast = connection.session.toast else { return nil }
        guard let conversationId = connection.session.toastConversationId else { return toast }
        return visibleConversation?.serverId == connection.id && visibleConversation?.conversationId == conversationId
            ? toast
            : nil
    }

    /// 旧单值缺省时回退到首台连接；否则按 serverId 精确查找
    private func resolvedConnection(serverId: String?) -> ServerConnection<ConversationModels>? {
        guard let serverId, !serverId.isEmpty else { return connections.first }
        return pool.connection(for: serverId)
    }

    /// 绑定远程媒体回调：按 RemoteFiles 实例身份精确路由到所属连接，零跨服猜测
    private func bindRemoteMedia() {
        RemoteMedia.onToast = { [weak self] files, message in
            guard let self else { return }
            let connection = files.flatMap { target in
                self.connections.first { $0.session.remoteFiles === target }
            } ?? self.connections.first
            connection?.session.toast = message
        }
        RemoteMedia.isConnected = { [weak self] files in
            guard let self else { return false }
            let connection = files.flatMap { target in
                self.connections.first { $0.session.remoteFiles === target }
            } ?? self.connections.first
            return connection?.session.remoteConnected == true
        }
    }

    /// 分享目标连接的判定结果
    private enum ShareRouteDecision {
        case ready(ServerConnection<ConversationModels>)
        case wait
        case drop
    }

    /// 消费分享扩展排队的内容：连接就绪且快照加载后，文字与链接、附件放进目标会话草稿并跳过去（不自动发送）
    func applyPendingShares() {
        let eligible = connections.filter { $0.isConnectionReady && $0.session.mirror.hasLoadedSnapshot }
        guard !eligible.isEmpty else { return }
        let items = SharedStore.drainPendingShares()
        guard !items.isEmpty else { return }
        var lastTarget: ConversationRef?
        var unresolved: [PendingShare] = []
        for item in items {
            let connection: ServerConnection<ConversationModels>
            switch shareConnection(for: item, eligible: eligible) {
            case .ready(let matched):
                connection = matched
            case .wait:
                unresolved.append(item)
                continue
            case .drop:
                continue
            }
            let mirror = connection.session.mirror
            let target: ChatTarget
            switch Self.shareTarget(
                preferredId: item.conversationId,
                mirror: mirror,
                serverId: connection.id,
                isFallbackConnection: connection.id == eligible.first?.id
            ) {
            case .target(let resolved):
                target = resolved
            case .unavailablePreferred:
                connection.session.toast = L(
                    "该推荐会话已失效，请点 \(L10n.appName) 图标重新分享",
                    "This suggested chat is no longer available. Share to \(L10n.appName) directly."
                )
                continue
            case .noAvailableTarget:
                unresolved.append(item)
                continue
            }
            if !item.text.isEmpty {
                connection.session.drafts.appendPlainText(item.text, for: target.id)
            }
            for attachment in item.attachments {
                if let content = Self.draftAttachment(for: attachment) {
                    connection.session.drafts.addAttachment(content, for: target.id)
                }
            }
            lastTarget = ConversationRef(serverId: connection.id, conversationId: target.id)
        }
        // 目标服务器仍在连接中或暂时没有会话时留回队列，等就绪后再放
        for item in unresolved {
            SharedStore.enqueuePendingShare(item)
        }
        if let lastTarget {
            NavigationRequest.shared.target = .conversation(lastTarget, projectId: nil)
        }
    }

    /// 分享内容落到哪台连接：显式 serverId 精确匹配；旧数据缺省时优先等待最近会话所属活跃连接，避免多服竞速错投
    private func shareConnection(
        for item: PendingShare,
        eligible: [ServerConnection<ConversationModels>]
    ) -> ShareRouteDecision {
        if let serverId = item.serverId, !serverId.isEmpty {
            let id = ServerIdentifier.normalize(serverId)
            if let ready = eligible.first(where: { $0.id == id }) {
                return .ready(ready)
            }
            if let pending = connections.first(where: { $0.id == id }), pending.session.remoteRejection == nil {
                return .wait
            }
            return .drop
        }
        if let last = SharedStore.lastConversationRef, !last.serverId.isEmpty {
            if let ready = eligible.first(where: { $0.id == last.serverId }) {
                return .ready(ready)
            }
            if let pending = connections.first(where: { $0.id == last.serverId }), pending.session.remoteRejection == nil {
                return .wait
            }
        }
        guard let fallback = eligible.first else { return .wait }
        return .ready(fallback)
    }

    /// 分享内容的目标会话：按共享解析策略解析显式顶部推荐或普通分享入口的目标会话
    private static func shareTarget(
        preferredId: String?,
        mirror: EngineMirror,
        serverId: String,
        isFallbackConnection: Bool
    ) -> ShareTargetResolution {
        var lastOpenedId: String?
        if let ref = SharedStore.lastConversationRef {
            if ref.serverId.isEmpty {
                if isFallbackConnection { lastOpenedId = ref.conversationId }
            } else if ref.serverId == serverId {
                lastOpenedId = ref.conversationId
            }
        }
        return ShareTargetResolver.resolve(preferredId: preferredId, lastOpenedId: lastOpenedId, in: mirror)
    }

    /// 把分享交接项组装成草稿附件：链接直接用网址，其余落盘到临时目录
    private static func draftAttachment(for attachment: PendingShareAttachment) -> AttachmentItem? {
        let kind = AttachmentItem.Kind(rawValue: attachment.kindRawValue) ?? .file
        if kind == .url {
            guard let url = String(data: attachment.data, encoding: .utf8), !url.isEmpty else { return nil }
            return AttachmentItem(kind: .url, displayName: attachment.displayName, pathOrURL: url)
        }
        guard let file = stagePendingAttachment(attachment) else { return nil }
        return AttachmentItem(kind: kind, displayName: attachment.displayName, pathOrURL: file.path, isTemporary: true)
    }

    /// 把分享扩展写入钥匙串的附件落盘到本机临时目录供 `sendDraft` 上传
    private static func stagePendingAttachment(_ attachment: PendingShareAttachment) -> URL? {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LuluBotUploads", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let target = dir.appendingPathComponent(attachment.displayName)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try attachment.data.write(to: target)
            return target
        } catch {
            return nil
        }
    }
}
