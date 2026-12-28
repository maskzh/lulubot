import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import QuickLookUI

/// Mac 制品预览打开器：按 kind 分派（网页走独立预览窗，其余下载到本地缓存后走系统快速查看）
@MainActor
enum MacArtifactOpener {
    /// 打开制品条目
    static func open(
        _ entry: ArtifactEntry<ConversationModels>,
        onError: @escaping (String) -> Void
    ) {
        switch ArtifactPresentation(kind: entry.meta.kind) {
        case .web:
            openWeb(entry, version: nil, onError: onError)
        case .image, .video, .file:
            openFile(entry, onError: onError)
        }
    }

    /// 网页：打开应用内网页预览窗口（可指定历史版本）
    static func openWeb(
        _ entry: ArtifactEntry<ConversationModels>,
        version: Int?,
        onError: @escaping (String) -> Void
    ) {
        let ref = entry.meta.webReference(version: version)
        guard let url = entry.connection.session.resolveArtifactHTTPURL(for: ref) else {
            onError(L("无法打开预览：服务端地址未就绪", "Can't open preview: server address unavailable"))
            return
        }
        ArtifactWebWindowController.shared.open(reference: ref, url: url)
    }

    /// 图片 / 视频 / 未知类型：下载到本地缓存后走系统快速查看
    static func openFile(
        _ entry: ArtifactEntry<ConversationModels>,
        onError: @escaping (String) -> Void
    ) {
        guard let ref = entry.meta.fileReference(),
              let url = entry.connection.session.resolveArtifactHTTPURL(for: ref) else {
            onError(L("无法打开内容：服务端地址未就绪", "Can't open content: server address unavailable"))
            return
        }
        let title = entry.meta.title
        let serverId = entry.serverId
        Task { @MainActor in
            guard let localURL = await ArtifactMediaCache.localURL(for: url, serverId: serverId) else {
                onError(L("无法打开「\(title)」", "Can't open \"\(title)\""))
                return
            }
            QuickLookPresenter.shared.preview(url: localURL, isLocal: true)
        }
    }
}
