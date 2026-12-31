import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import QuickLookUI

/// Mac 制品预览打开器：按 kind 分派（网页走独立预览窗，其余下载到本地缓存后走系统快速查看）
@MainActor
enum MacArtifactOpener {
    /// 打开制品条目（网格、搜索与右键菜单入口）
    static func open(
        _ entry: ArtifactEntry<ConversationModels>,
        onError: @escaping (String) -> Void
    ) {
        open(ArtifactReference(id: entry.meta.id), meta: entry.meta, connection: entry.connection, onError: onError)
    }

    /// 打开制品引用（对话流链接与卡片入口，与网格共用同一分派与错误口径）
    static func open(
        _ reference: ArtifactReference,
        meta: ArtifactMeta? = nil,
        connection: MacConnection,
        onError: @escaping (String) -> Void
    ) {
        let resolvedMeta = meta ?? connection.session.mirror.artifact(id: reference.id)
        switch ArtifactPresentation(kind: resolvedMeta?.kind ?? "") {
        case .web:
            let target = reference.assetPath == nil
                ? (resolvedMeta?.webReference(version: reference.version) ?? reference)
                : reference
            openWebReference(target, connection: connection, onError: onError)
        case .image, .video, .file:
            let target = reference.resolvedFileReference(meta: resolvedMeta)
            openFileReference(target, title: resolvedMeta?.title ?? reference.id, connection: connection, onError: onError)
        }
    }

    /// 网页：打开应用内网页预览窗口（可指定历史版本）
    static func openWeb(
        _ entry: ArtifactEntry<ConversationModels>,
        version: Int?,
        onError: @escaping (String) -> Void
    ) {
        openWebReference(entry.meta.webReference(version: version), connection: entry.connection, onError: onError)
    }

    private static func openWebReference(
        _ reference: ArtifactReference,
        connection: MacConnection,
        onError: @escaping (String) -> Void
    ) {
        guard let url = connection.session.resolveArtifactHTTPURL(for: reference) else {
            onError(L("无法打开预览：服务端地址未就绪", "Can't open preview: server address unavailable"))
            return
        }
        ArtifactWebWindowController.shared.open(reference: reference, url: url, serverId: connection.id)
    }

    private static func openFileReference(
        _ reference: ArtifactReference,
        title: String,
        connection: MacConnection,
        onError: @escaping (String) -> Void
    ) {
        guard let url = connection.session.resolveArtifactHTTPURL(for: reference) else {
            onError(L("无法打开内容：服务端地址未就绪", "Can't open content: server address unavailable"))
            return
        }
        let serverId = connection.id
        Task { @MainActor in
            guard let localURL = await ArtifactMediaCache.localURL(for: url, serverId: serverId) else {
                onError(L("无法打开「\(title)」", "Can't open \"\(title)\""))
                return
            }
            QuickLookPresenter.shared.preview(url: localURL, isLocal: true)
        }
    }
}
