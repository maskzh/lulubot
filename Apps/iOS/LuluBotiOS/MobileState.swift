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
    /// 内置 Tailscale（开启后连 tailnet 地址走 App 自带的节点）
    let tailnet = BuiltInTailnet()
    /// 各会话的对话模型（与 Mac 共用，换 server 重连时保留）
    @ObservationIgnored private(set) var conversationModels: ConversationModels?

    var mirror: EngineMirror? { session?.mirror }

    init() {
        address = SharedStore.serverAddress
        // 节点刚上线时立即重连，不等重连退避
        tailnet.onRunning = { [weak self] in self?.connect() }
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

    /// 重新连接：回到前台时后台连接可能已被系统回收，换新连接重新拉快照
    func connect() {
        guard let endpoint = Self.endpoint(for: address) else {
            session?.client.stop()
            session = nil
            conversationModels = nil
            return
        }
        let client = EngineClient(endpoint: endpoint, serverURL: nil, kind: .mobile)
        if let session {
            session.replaceClient(client)
            return
        }
        let session = EngineSession(client: client)
        let models = ConversationModels(mirror: session.mirror, chatFontSize: ChatFontSize.mobile, showsReplyActions: false)
        session.onEvent = { event, changed in
            if changed { models.apply(event) }
        }
        session.start()
        conversationModels = models
        self.session = session
    }
}
