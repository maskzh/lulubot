import Foundation
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import LuluBotKit
import Observation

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
    /// 最近一次触发回前台重连的时间（去重 willEnterForeground 与 scenePhase.active 的背靠背回调）
    @ObservationIgnored private var lastForegroundResumeAt: ContinuousClock.Instant?
    /// 回前台重连去重窗口
    private static let foregroundResumeDebounce: Duration = .milliseconds(500)

    var mirror: EngineMirror? { session?.mirror }

    init() {
        address = SharedStore.serverAddress
        // 节点刚上线时立即重连，不等重连退避；还没选过服务端时顺带查找一次（只找到一台就自动选上），其余时候由用户手动查找
        tailnet.onRunning = { [weak self] in
            guard let self else { return }
            if session?.remoteConnected != true { connect() }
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
        // iOS 胶囊另行展示在输入框上方，不在纯文本输入框里补空格
        session.drafts.separatesInlineTokensWithSpace = false
        let models = ConversationModels(mirror: session.mirror, chatFontSize: ChatFontSize.mobile, showsReplyActions: false)
        session.onEvent = { event, changed in
            if changed { models.apply(event) }
        }
        session.start()
        conversationModels = models
        self.session = session
        bindRemoteMedia(to: session)
    }

    /// 退到后台：落盘缓存并安静挂起连接，更新分享推荐
    func handleDidEnterBackground() {
        session?.saveCache()
        session?.client.pause()
        if let mirror, mirror.hasLoadedSnapshot { ConversationShortcuts.save(mirror) }
    }

    /// 非冷启动回到前台（切换 App、锁屏解锁、URL 唤起等）：重置失效的 tailnet 转发口，重新校验连接并增量同步数据
    func handleForegroundResume() {
        let now = ContinuousClock.now
        if let last = lastForegroundResumeAt, now - last < Self.foregroundResumeDebounce { return }
        lastForegroundResumeAt = now
        tailnet.resume()
        connect()
        flushPendingShares()
    }

    private func bindRemoteMedia(to session: EngineSession) {
        RemoteMedia.onToast = { [weak session] message in
            session?.toast = message
        }
        RemoteMedia.isConnected = { [weak session] in
            session?.remoteConnected == true
        }
    }

    /// 消费分享扩展排队的待发送消息：连上 server 且拿到快照后逐条经共享 `submitDraft` 发出
    func flushPendingShares() {
        guard !isFlushingShares,
              let session,
              session.remoteConnected == true,
              session.mirror.hasLoadedSnapshot else { return }
        let items = SharedStore.drainPendingShares()
        guard !items.isEmpty else { return }
        isFlushingShares = true
        Task {
            defer { isFlushingShares = false }
            for item in items {
                guard let target = session.mirror.target(for: item.conversationId) else { continue }
                if !item.text.isEmpty {
                    let existing = session.drafts.editableText(for: target.id)
                    let combined = existing.isEmpty ? item.text : "\(existing)\n\(item.text)"
                    session.drafts.setEditableText(combined, for: target.id)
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
                await session.submitDraft(to: target)
            }
            // 发送期间若又有新分享入队，顺带继续消费
            if !SharedStore.pendingShares().isEmpty {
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
