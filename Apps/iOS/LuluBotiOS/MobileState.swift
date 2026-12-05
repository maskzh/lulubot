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
    /// 服务器地址的 UserDefaults 键
    private static let addressDefaultsKey = "serverAddress"

    private(set) var address: String
    private(set) var session: EngineSession?
    /// 各会话的对话模型（与 Mac 共用，换 server 重连时保留）
    @ObservationIgnored private(set) var conversationModels: ConversationModels?

    var mirror: EngineMirror? { session?.mirror }

    init() {
        address = UserDefaults.standard.string(forKey: Self.addressDefaultsKey) ?? ""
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
        UserDefaults.standard.set(trimmed, forKey: Self.addressDefaultsKey)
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
