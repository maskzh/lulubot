import Foundation
import LuluBotClient
import LuluBotCore
import LuluBotKit
import Observation

/// iOS 端状态：远程 server 地址与一条连接会话；业务状态全部来自共享的 `EngineMirror`
@MainActor
@Observable
final class MobileState {
    /// 服务器地址的 UserDefaults 键
    private static let addressDefaultsKey = "serverAddress"
    /// 提示自动消失的时长
    private static let toastDuration: Duration = .seconds(2.6)

    private(set) var address: String
    private(set) var session: EngineSession?
    /// 轻量提示（操作失败、server 推来的提示），自动消失
    private(set) var toast: String?
    @ObservationIgnored private var toastTask: Task<Void, Never>?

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
            RemoteFiles.shared.reset(client: nil)
            session?.client.stop()
            session = nil
            return
        }
        let client = EngineClient(endpoint: endpoint, serverURL: nil, kind: .mobile)
        RemoteFiles.shared.reset(client: client)
        if let session {
            session.replaceClient(client)
            return
        }
        let session = EngineSession(client: client)
        session.onEvent = { [weak self] event, _ in
            if case .toast(let message) = event { self?.show(message) }
        }
        session.start()
        self.session = session
    }

    // MARK: - 操作

    /// 发送会话草稿（与 Mac 同一流程），失败时提示并保留草稿
    func sendDraft(to target: ChatTarget) async {
        do {
            try await session?.sendDraft(to: target, mentionCatalog: session?.mirror.mentionCatalog(for: target) ?? [])
        } catch {
            show(L("发送失败：\(error.localizedDescription)", "Failed to send: \(error.localizedDescription)"))
        }
    }

    /// 新建 Bot，成功时返回它
    func createBot(agent: ExternalAgent) async -> Bot? {
        do {
            if case .bot(let bot) = try await session?.request(.createBot(agent: agent)) { return bot }
        } catch {
            show(L("创建失败：\(error.localizedDescription)", "Failed to create: \(error.localizedDescription)"))
        }
        return nil
    }

    /// 新建群聊，成功时返回它
    func createGroup(_ draft: GroupDraft) async -> BotGroup? {
        do {
            if case .group(let group) = try await session?.request(.createGroup(name: draft.name, memberIds: draft.memberIds)) { return group }
        } catch {
            show(L("创建失败：\(error.localizedDescription)", "Failed to create: \(error.localizedDescription)"))
        }
        return nil
    }

    /// 发出不需要结果的操作，失败时提示
    func perform(_ request: EngineRequest) {
        Task {
            do {
                try await session?.request(request)
            } catch {
                show(error.localizedDescription)
            }
        }
    }

    private func show(_ message: String) {
        toast = message
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: Self.toastDuration)
            guard !Task.isCancelled, self?.toast == message else { return }
            self?.toast = nil
        }
    }
}
