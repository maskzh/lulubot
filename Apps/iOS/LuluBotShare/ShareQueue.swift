import Foundation
import Intents
import LuluBotClient
import LuluBotCore
import UniformTypeIdentifiers

/// 分享扩展的读取与入队：把系统分享进来的文字、链接与文件写入共享队列，
/// 由主 App 放进目标会话（分享面板点选的 Bot 或最近打开的会话）的输入框（扩展是独立进程，没有内置 Tailscale 节点）
enum ShareQueue {
    /// 读取并暂存全部分享内容；返回失败原因（nil 表示成功）
    static func enqueue(from context: NSExtensionContext?) async -> Error? {
        let providers = (context?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
        var lines: [String] = []
        var attachments: [PendingShareAttachment] = []
        for provider in providers {
            switch await SharedItemLoader.load(SharedItemLoader.Provider(value: provider)) {
            case .text(let line):
                lines.append(line)
            case .link(let url):
                attachments.append(linkAttachment(for: url))
            case .file(let item):
                guard let attachment = packAttachment(item) else {
                    return ShareQueueError.attachmentTooLarge(name: item.displayName)
                }
                attachments.append(attachment)
            case nil:
                break
            }
        }
        let text = lines.joined(separator: "\n")
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty else {
            return ShareQueueError.unsupportedContent
        }
        let target = targetConversation(in: context)
        let pending = PendingShare(
            id: UUID().uuidString,
            conversationId: target?.conversationId,
            serverId: target?.serverId,
            text: text,
            attachments: attachments
        )
        guard SharedStore.enqueuePendingShare(pending) else {
            return ShareQueueError.storageFailed
        }
        return nil
    }

    /// 分享面板顶部点选具体 Bot 时系统带来目标会话，从普通入口分享没有；优先按复合键精确解析，旧数据回退按会话 ID 反查
    private static func targetConversation(in context: NSExtensionContext?) -> (conversationId: String, serverId: String?)? {
        guard let intent = context?.intent as? INSendMessageIntent else { return nil }
        guard let rawId = ShareIntentTarget.conversationId(
            conversationIdentifier: intent.conversationIdentifier,
            recipientIdentifiers: (intent.recipients ?? []).compactMap { $0.personHandle?.value }
        ) else { return nil }
        if let ref = ConversationRef(rawValue: rawId) {
            return (ref.conversationId, ref.serverId)
        }
        let serverId = SharedStore.conversations().first { $0.id == rawId }?.serverId
        return (rawId, serverId)
    }

    /// 链接以共享附件的形式传递：data 里存网址字符串，主 App 组装成链接胶囊
    private static func linkAttachment(for url: URL) -> PendingShareAttachment {
        PendingShareAttachment(
            kindRawValue: AttachmentItem.Kind.url.rawValue,
            displayName: url.host ?? url.absoluteString,
            data: Data(url.absoluteString.utf8)
        )
    }

    /// 把临时附件读入内存供共享钥匙串传递；超限图片经共享压缩器缩放转 JPEG，仍超限则返回 nil
    private static func packAttachment(_ item: AttachmentItem) -> PendingShareAttachment? {
        let url = URL(fileURLWithPath: item.pathOrURL)
        if item.kind == .image {
            guard let optimized = ImageUploadOptimizer.optimize(fileAt: url, policy: .sharePolicy) else { return nil }
            let displayName = optimized.wasReencoded
                ? "\(url.deletingPathExtension().lastPathComponent).\(optimized.fileExtension)"
                : item.displayName
            return PendingShareAttachment(kindRawValue: AttachmentItem.Kind.image.rawValue, displayName: displayName, data: optimized.data)
        }
        guard let raw = try? Data(contentsOf: url), raw.count <= PendingShareConfig.maxAttachmentBytes else { return nil }
        return PendingShareAttachment(kindRawValue: item.kind.rawValue, displayName: item.displayName, data: raw)
    }
}

/// 分享入队失败的原因（由分享入口展示一句话说明）
enum ShareQueueError: LocalizedError {
    case attachmentTooLarge(name: String)
    case unsupportedContent
    case storageFailed

    var errorDescription: String? {
        switch self {
        case .attachmentTooLarge(let name):
            return L("「\(name)」体积过大，请直接在 \(L10n.appName) 内添加发送", "\"\(name)\" is too large to share here. Attach it directly in \(L10n.appName).")
        case .unsupportedContent:
            return L("暂不支持分享此内容，请直接在 \(L10n.appName) 内发送", "This content cannot be shared here. Send it directly in \(L10n.appName).")
        case .storageFailed:
            return L("无法暂存分享内容，请直接在 \(L10n.appName) 内发送", "Could not queue shared content. Send it directly in \(L10n.appName).")
        }
    }
}

/// 一项分享内容
enum SharedItem: Sendable {
    case text(String)
    case link(URL)
    case file(AttachmentItem)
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
                    continuation.resume(returning: url.map { .link($0) })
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
        return .file(AttachmentItem(kind: MediaFileClassifier.kind(forPath: target.path), displayName: name, pathOrURL: target.path, isTemporary: true))
    }
}
