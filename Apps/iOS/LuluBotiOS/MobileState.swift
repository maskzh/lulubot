import Foundation
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import LuluBotKit
import Observation
import UserNotifications

/// iOS 端状态：远程 server 地址与一条连接会话；业务状态、操作、提示与草稿全部在共享的 `EngineSession`
@MainActor
@Observable
final class MobileState {
    private(set) var address: String
    private(set) var session: EngineSession?
    /// 内置 Tailscale（一直开启，连 tailnet 地址走 App 自带的节点）
    let tailnet = BuiltInTailnet()
    /// 各会话的对话模型（与 Mac 共用，换 server 重连时保留）
    @ObservationIgnored private(set) var conversationModels: ConversationModels?
    /// 正在消费分享扩展排队的待发送消息（防止并发重复发送）
    @ObservationIgnored private var isFlushingShares = false
    /// 前后台重连决策状态机
    @ObservationIgnored private var foregroundResume = ForegroundResumeCoordinator()
    /// 场景是否处于前台活跃状态（仅前台活跃且授权通知时同步桌面角标）
    @ObservationIgnored private var isSceneActive = true
    /// 上一次已同步到系统的 App 图标角标数（避免重复写系统通知中心）
    @ObservationIgnored private var lastSyncedBadgeCount: Int?

    /// 导航栈里最上层的聊天页所属会话（含其上推入的会话详情页），用于只显示该会话的提示
    var visibleConversationId: String?
    /// 当前展示的新回复提示（连续回复只保留最新一条）
    private var pendingReplyToast: ReplyToastItem?

    var mirror: EngineMirror? { session?.mirror }

    /// 底层连接是否已健康就绪（同时满足 remoteConnected == true 且 client.isReady == true）
    private var isConnectionHealthy: Bool {
        session?.isConnectionReady == true
    }

    /// 当前是否有在途上传/发送任务
    private var hasInFlightSend: Bool {
        !(session?.sendingConversationIds.isEmpty ?? true)
    }

    init() {
        address = SharedStore.serverAddress
        // 节点刚上线时立即重连，不等重连退避；还没选过服务端时顺带查找一次（只找到一台就自动选上），其余时候由用户手动查找
        tailnet.onRunning = { [weak self] in
            guard let self else { return }
            if !isConnectionHealthy && !hasInFlightSend { connect() }
            if address.isEmpty { Task { await self.tailnet.discover() } }
        }
        tailnet.onDiscovered = { [weak self] servers in
            guard let self, let server = TailnetPeer.autoSelected(from: servers, currentAddress: self.address) else { return }
            self.updateAddress(server.dnsName)
        }
        connect()
    }

    /// 解析 `地址:端口`（端口可省略），无效时返回 nil
    static func endpoint(for address: String) -> EngineEndpoint? {
        EngineEndpoint.webSocket(parsing: address.trimmingCharacters(in: .whitespacesAndNewlines), defaultPort: EngineProtocol.defaultPort)
    }

    /// 保存地址并重连；地址无效时返回 false
    @discardableResult
    func updateAddress(_ next: String) -> Bool {
        let trimmed = next.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.endpoint(for: trimmed) != nil else { return false }
        // 存进共享存储，分享扩展也用它连 server
        SharedStore.serverAddress = trimmed
        address = trimmed
        connect()
        return true
    }

    /// 重新连接：同一台 server 立即重连并补发事件；换了 server 才换新连接、重拉快照
    func connect() {
        guard let endpoint = Self.endpoint(for: address) else {
            session?.client.stop()
            session = nil
            conversationModels = nil
            return
        }
        // 同一台 server 只重连：状态切为连接中并按事件位置补发，列表不清空、不闪加载
        if let session, session.client.endpoint == endpoint {
            session.reconnect()
            return
        }
        let client = EngineClient(endpoint: endpoint, serverURL: nil, kind: .mobile)
        if let session {
            session.replaceClient(client)
            bindRemoteMedia(to: session)
            return
        }
        let session = EngineSession(client: client, cache: .standard)
        let models = ConversationModels(mirror: session.mirror, chatFontSize: ChatFontSize.mobile, showsReplyActions: false)
        models.earlierHistoryLoader = { [session] conversationId, beforeTaskId, limit in
            guard case .taskHistory(let page) = try? await session.request(.taskHistory(
                conversationId: conversationId, beforeTaskId: beforeTaskId, limit: limit
            )) else { return nil }
            return page
        }
        session.onEvent = { [weak self] event, changed in
            if changed {
                models.apply(event)
                self?.syncAppBadgeIfAuthorized()
            }
            self?.handleReplyToast(event)
        }
        session.onConnected = { [weak self] in
            self?.flushPendingShares()
        }
        session.start()
        conversationModels = models
        self.session = session
        bindRemoteMedia(to: session)
    }

    /// 收到 `willEnterForegroundNotification`：按状态机决定是否重置转发口并重连
    func handleWillEnterForeground() {
        guard foregroundResume.handleWillEnterForeground(
            isConnectionHealthy: isConnectionHealthy,
            hasInFlightSend: hasInFlightSend
        ) else { return }
        performForegroundResume()
    }

    /// 退到后台：落盘缓存并安静挂起连接，更新分享推荐
    func handleDidEnterBackground() {
        isSceneActive = false
        foregroundResume.handleDidEnterBackground()
        session?.saveCache()
        session?.client.pause()
        if let mirror, mirror.hasLoadedSnapshot { ConversationShortcuts.save(mirror) }
    }

    /// 场景进入 `.inactive`
    func handleDidBecomeInactive() {
        isSceneActive = false
        foregroundResume.handleDidBecomeInactive()
    }

    /// 场景进入 `.active`：按状态机决定是否需要重连，不重复掐断在途握手或健康连接
    func handleDidBecomeActive() {
        isSceneActive = true
        let shouldResume = foregroundResume.handleDidBecomeActive(
            isConnectionHealthy: isConnectionHealthy,
            isDisconnected: session?.remoteConnected == false,
            hasInFlightSend: hasInFlightSend
        )
        if shouldResume {
            performForegroundResume()
        } else {
            flushPendingShares()
        }
        syncAppBadgeIfAuthorized()
    }

    /// 前台活跃且已获通知授权时，将总未读数同步到 iOS 桌面图标角标
    private func syncAppBadgeIfAuthorized() {
        guard isSceneActive else { return }
        let count = mirror?.totalUnreadCount ?? 0
        guard lastSyncedBadgeCount != count else { return }
        lastSyncedBadgeCount = count
        Task {
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral:
                try? await center.setBadgeCount(count)
            default:
                break
            }
        }
    }

    /// 执行回前台重连：重置失效的 tailnet 转发口，重新校验连接并增量同步数据
    private func performForegroundResume() {
        tailnet.resume()
        connect()
    }

    /// 收到 Bot 最终回复时，在没打开该会话且 App 在前台的情况下弹应用内提示
    private func handleReplyToast(_ event: EngineEvent) {
        guard case .notify(.reply(let summary), let botId, let conversationId) = event else { return }
        let targetId = conversationId ?? botId
        guard ReplyToastPolicy.shouldPresent(
            conversationId: targetId,
            visibleConversationId: visibleConversationId,
            isForeground: isSceneActive
        ), let bot = mirror?.bots.first(where: { $0.id == botId }) else { return }
        let item = ReplyToastPolicy.merge(
            pending: pendingReplyToast,
            incoming: ReplyToastItem(
                conversationId: targetId,
                message: ReplyToastPolicy.message(botName: bot.name, reply: summary)
            )
        )
        pendingReplyToast = item
        session?.showReplyToast(item.message, conversationId: item.conversationId)
    }

    /// 点击新回复提示：跳到对应会话并收起提示
    func openReplyToastConversation() {
        guard let item = pendingReplyToast else { return }
        pendingReplyToast = nil
        session?.toast = nil
        NavigationRequest.shared.conversationId = item.conversationId
    }

    private func bindRemoteMedia(to session: EngineSession) {
        RemoteMedia.onToast = { [weak session] message in
            session?.toast = message
        }
        RemoteMedia.isConnected = { [weak session] in
            session?.remoteConnected == true
        }
    }

    /// 消费分享扩展排队的待发送消息：必须确认连接真正就绪且快照已加载才取出队列，避免 pause 状态分裂提前清空钥匙串
    func flushPendingShares() {
        guard !isFlushingShares,
              let session,
              session.isConnectionReady,
              session.mirror.hasLoadedSnapshot else { return }
        let items = SharedStore.drainPendingShares()
        guard !items.isEmpty else { return }
        isFlushingShares = true
        Task {
            defer { isFlushingShares = false }
            for (index, item) in items.enumerated() {
                guard let target = session.mirror.target(for: item.conversationId) else { continue }
                if !item.text.isEmpty {
                    session.drafts.appendPlainText(item.text, for: target.id)
                }
                for attachment in item.attachments {
                    if let url = Self.stagePendingAttachment(attachment) {
                        let kind = ContextAttachment.Kind(rawValue: attachment.kindRawValue) ?? .file
                        session.drafts.addAttachment(
                            ContextAttachment(kind: kind, displayName: attachment.displayName, pathOrURL: url.path, isTemporary: true),
                            for: target.id
                        )
                    }
                }
                ConversationShortcuts.donate(target, mirror: session.mirror)
                let sent = await session.submitDraft(to: target)
                if !sent && !session.isConnectionReady {
                    // 瞬时断连时当前条保留在草稿中供用户重发，尚未尝试的后续分享重新入队等待重连后自动消费
                    for remaining in items.dropFirst(index + 1) {
                        SharedStore.enqueuePendingShare(remaining)
                    }
                    break
                }
            }
            // 发送期间若又有新分享入队且连接仍健康，顺带继续消费
            if session.isConnectionReady && !SharedStore.pendingShares().isEmpty {
                flushPendingShares()
            }
        }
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
