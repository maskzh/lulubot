import Foundation
import Intents
import LuluBotClient
import LuluBotCore
import LuluBotKit
import Observation
import UniformTypeIdentifiers

/// 分享扩展的状态：读取分享进来的文字与文件，连上 server 后走与 App 相同的 `sendDraft` 发出
@MainActor
@Observable
final class ShareComposer {
    /// 等待连上 server 并拿到快照的最长时间
    private static let connectTimeout: Duration = .seconds(15)
    /// 检查快照是否到达的间隔
    private static let pollInterval: Duration = .milliseconds(100)

    let conversations = SharedStore.conversations()
    var selectedId: String?
    var text = ""
    private(set) var attachments: [ContextAttachment] = []
    private(set) var isLoading = true
    private(set) var isSending = false
    var errorMessage: String?
    @ObservationIgnored private let context: NSExtensionContext?

    init(context: NSExtensionContext?) {
        self.context = context
        // 从分享面板顶部的推荐会话进来时，系统带上登记时的会话 ID
        selectedId = (context?.intent as? INSendMessageIntent)?.conversationIdentifier
    }

    var selected: ConversationShortcut? { conversations.first { $0.id == selectedId } }

    var canSend: Bool {
        selected != nil && !isLoading && !isSending
            && (!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty)
    }

    /// 读取分享内容：网址与文字进输入框，图片与文件作为附件
    func load() async {
        let providers = (context?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
        var lines: [String] = []
        for provider in providers {
            switch await SharedItemLoader.load(SharedItemLoader.Provider(value: provider)) {
            case .text(let line): lines.append(line)
            case .file(let item): attachments.append(item)
            case nil: break
            }
        }
        text = lines.joined(separator: "\n")
        isLoading = false
    }

    func send() async {
        guard let selected else { return }
        guard let endpoint = EngineEndpoint.webSocket(parsing: SharedStore.serverAddress, defaultPort: EngineProtocol.defaultPort) else {
            errorMessage = L("请先在 \(L10n.appName) 里设置服务器", "Set up the server in \(L10n.appName) first")
            return
        }
        isSending = true
        defer { isSending = false }
        let session = EngineSession(client: EngineClient(endpoint: endpoint, serverURL: nil, kind: .mobile))
        session.start()
        defer { session.client.stop() }
        let deadline = ContinuousClock.now.advanced(by: Self.connectTimeout)
        while !session.mirror.hasLoadedSnapshot {
            if let reason = session.remoteRejection {
                errorMessage = L("无法连接：\(reason)", "Can't connect: \(reason)")
                return
            }
            guard ContinuousClock.now < deadline else {
                errorMessage = L("连不上服务器", "Can't reach the server")
                return
            }
            try? await Task.sleep(for: Self.pollInterval)
        }
        guard let target = session.mirror.target(for: selected.id) else {
            errorMessage = L("「\(selected.name)」已被删除", "\(selected.name) has been deleted")
            return
        }
        session.drafts.setEditableText(text, for: target.id)
        for item in attachments { session.drafts.addAttachment(item, for: target.id) }
        do {
            try await session.sendDraft(to: target)
        } catch {
            errorMessage = L("发送失败：\(error.localizedDescription)", "Failed to send: \(error.localizedDescription)")
            return
        }
        MessageDonation.donate(selected)
        context?.completeRequest(returningItems: nil)
    }

    func cancel() {
        context?.cancelRequest(withError: CocoaError(.userCancelled))
    }
}

/// 一项分享内容
enum SharedItem: Sendable {
    case text(String)
    case file(ContextAttachment)
}

/// 读取分享内容；系统在后台队列回调，放在非隔离的类型里，避免回调闭包被推断为主线程隔离
enum SharedItemLoader {
    /// NSItemProvider 本身线程安全，只是没标 Sendable
    struct Provider: @unchecked Sendable {
        let value: NSItemProvider
    }

    static func load(_ wrapped: Provider) async -> SharedItem? {
        let provider = wrapped.value
        let types = provider.registeredContentTypes
        if types.contains(where: { $0.conforms(to: .url) && !$0.conforms(to: .fileURL) }) {
            return await withCheckedContinuation { continuation in
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    continuation.resume(returning: url.map { .text($0.absoluteString) })
                }
            }
        }
        if types.contains(where: { $0.conforms(to: .plainText) }) {
            return await withCheckedContinuation { continuation in
                _ = provider.loadObject(ofClass: String.self) { text, _ in
                    continuation.resume(returning: text.map { .text($0) })
                }
            }
        }
        guard let type = types.first(where: { $0.conforms(to: .data) || $0.conforms(to: .package) }) ?? types.first else { return nil }
        let suggestedName = provider.suggestedName
        return await withCheckedContinuation { continuation in
            _ = provider.loadFileRepresentation(for: type, openInPlace: false) { url, _, _ in
                // 回调返回后系统会删掉临时文件，先拷一份
                continuation.resume(returning: url.flatMap { staged(copyOf: $0, suggestedName: suggestedName, type: type) })
            }
        }
    }

    private static func staged(copyOf source: URL, suggestedName: String?, type: UTType) -> SharedItem? {
        var name = suggestedName ?? source.deletingPathExtension().lastPathComponent
        if let ext = source.pathExtension.isEmpty ? type.preferredFilenameExtension : source.pathExtension {
            name += ".\(ext)"
        }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LuluBotUploads", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let target = directory.appendingPathComponent(name)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: source, to: target)
        } catch {
            return nil
        }
        return .file(ContextAttachment(kind: MediaFileClassifier.kind(forPath: target.path), displayName: name, pathOrURL: target.path, isTemporary: true))
    }
}
