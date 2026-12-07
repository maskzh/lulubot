import Foundation
import Intents
import LuluBotClient
import LuluBotCore
import LuluBotKit
import Observation
import UniformTypeIdentifiers

/// 分享扩展的状态：读取分享进来的文字与文件，写入共享队列后立即拉起主 App 发出（分享扩展是独立进程，没有内置 Tailscale 节点）
@MainActor
@Observable
final class ShareComposer {
    let conversations = SharedStore.conversations()
    var selectedId: String?
    var text = ""
    private(set) var attachments: [ContextAttachment] = []
    private(set) var isLoading = true
    private(set) var isSending = false
    var errorMessage: String?
    @ObservationIgnored private let context: NSExtensionContext?
    /// 拉起主 App 的回调（由 ShareViewController 通过 responder 链调用 UIApplication.open 并在系统回调后通知）
    @ObservationIgnored private let openHostApp: (URL, @escaping @MainActor () -> Void) -> Void

    init(
        context: NSExtensionContext?,
        openHostApp: @escaping (URL, @escaping @MainActor () -> Void) -> Void = { _, completion in completion() }
    ) {
        self.context = context
        self.openHostApp = openHostApp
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
        guard EngineEndpoint.webSocket(parsing: SharedStore.serverAddress, defaultPort: EngineProtocol.defaultPort) != nil else {
            errorMessage = L("请先在 \(L10n.appName) 里设置服务器", "Set up the server in \(L10n.appName) first")
            return
        }
        isSending = true
        defer { isSending = false }

        var packed: [PendingShareAttachment] = []
        for item in attachments {
            guard let attachment = Self.packAttachment(item) else {
                errorMessage = L("「\(item.displayName)」体积过大，请直接在 \(L10n.appName) 内添加发送", "\"\(item.displayName)\" is too large to share here. Attach it directly in \(L10n.appName).")
                return
            }
            packed.append(attachment)
        }

        let pending = PendingShare(
            id: UUID().uuidString,
            conversationId: selected.id,
            text: text,
            attachments: packed
        )
        guard SharedStore.enqueuePendingShare(pending) else {
            errorMessage = L("无法暂存分享内容，请直接在 \(L10n.appName) 内发送", "Could not queue shared content. Send it directly in \(L10n.appName).")
            return
        }
        await MessageDonation.donateAndWait(selected)
        if let url = PendingShareConfig.openURL(for: selected.id) {
            await withCheckedContinuation { continuation in
                openHostApp(url) {
                    continuation.resume()
                }
            }
        }
        context?.completeRequest(returningItems: nil)
    }

    /// 把临时附件读入内存供共享钥匙串传递；超限图片经共享压缩器缩放转 JPEG，仍超限则返回 nil
    private static func packAttachment(_ item: ContextAttachment) -> PendingShareAttachment? {
        let url = URL(fileURLWithPath: item.pathOrURL)
        if item.kind == .image {
            guard let optimized = ImageUploadOptimizer.optimize(fileAt: url, policy: .sharePolicy) else { return nil }
            let displayName = optimized.wasReencoded
                ? "\(url.deletingPathExtension().lastPathComponent).\(optimized.fileExtension)"
                : item.displayName
            return PendingShareAttachment(kindRawValue: ContextAttachment.Kind.image.rawValue, displayName: displayName, data: optimized.data)
        }
        guard let raw = try? Data(contentsOf: url), raw.count <= PendingShareConfig.maxAttachmentBytes else { return nil }
        return PendingShareAttachment(kindRawValue: item.kind.rawValue, displayName: item.displayName, data: raw)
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
