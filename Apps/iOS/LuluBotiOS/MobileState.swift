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

    /// 发消息给 Bot 或群：附件先上传到 server，换成 server 上的路径（与 Mac 远程模式一致）；进行中的任务会由 server 并入为补充
    func send(_ text: String, attachments: [ContextAttachment], to target: ChatTarget) async -> Bool {
        guard let session else { return false }
        do {
            var context = ContextEnvelope()
            var tokens: [MessageSegment] = []
            for var item in attachments {
                item.pathOrURL = try await session.client.upload(fileURL: URL(fileURLWithPath: item.pathOrURL))
                // 上传目录会清空，需拷进 inbox
                item.isTemporary = true
                context.attachments.append(item)
                tokens.append(.token(InlineToken.fromAttachment(item)))
            }
            var segments: [MessageSegment] = tokens + (text.isEmpty ? [] : [.text(text)])
            switch target {
            case .bot(let bot):
                try await session.request(.dispatchUserMessage(
                    bot,
                    prompt: text.isEmpty ? L("请分析附带的上下文内容并给出简明结论。", "Please analyze the attached context and give a concise conclusion.") : text,
                    displayPrompt: text,
                    segments: tokens.isEmpty ? nil : segments,
                    context: context
                ))
            case .group(let group):
                // 手打的「@名字」转成 Bot 标签，与 Mac 群输入框一致
                segments = GroupChat.tokenizingMentions(in: segments, bots: session.mirror.bots)
                try await session.request(.postGroupMessage(
                    groupId: group.id,
                    prompt: text.isEmpty ? L("请看附带的内容", "Please check the attached content") : text,
                    segments: segments,
                    context: context
                ))
            }
            for item in attachments { try? FileManager.default.removeItem(atPath: item.pathOrURL) }
            return true
        } catch {
            show(L("发送失败：\(error.localizedDescription)", "Failed to send: \(error.localizedDescription)"))
            return false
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
