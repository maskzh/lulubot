import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI
import UIKit

/// iOS 制品引用统一预览分派：按 kind 选择沙箱网页 Sheet、原生多图预览、原生视频播放或缓存后系统预览
@MainActor
enum ArtifactPreviewPresenter {
    /// 展示制品：未知或已删除元数据按通用文件兜底
    static func present(
        reference: ArtifactReference,
        meta: ArtifactMeta? = nil,
        serverId: String,
        session: EngineSession,
        from presenter: UIViewController,
        dynamicTypeSize: DynamicTypeSize
    ) {
        let resolvedMeta = meta ?? session.mirror.artifact(id: reference.id)
        switch ArtifactPresentation(kind: resolvedMeta?.kind ?? "") {
        case .web:
            presentWeb(reference: reference, meta: resolvedMeta, session: session, from: presenter, dynamicTypeSize: dynamicTypeSize)
        case .image:
            presentImage(reference: reference, meta: resolvedMeta, serverId: serverId, session: session)
        case .video:
            presentVideo(reference: reference, meta: resolvedMeta, session: session, from: presenter, dynamicTypeSize: dynamicTypeSize)
        case .file:
            presentFileFallback(reference: reference, meta: resolvedMeta, serverId: serverId, session: session)
        }
    }

    /// 网页：沙箱预览 Sheet（默认打开当前版本，引用带版本时按版本打开）
    private static func presentWeb(
        reference: ArtifactReference,
        meta: ArtifactMeta?,
        session: EngineSession,
        from presenter: UIViewController,
        dynamicTypeSize: DynamicTypeSize
    ) {
        let target = reference.assetPath == nil ? (meta?.webReference(version: reference.version) ?? reference) : reference
        guard let url = session.resolveArtifactHTTPURL(for: target) else {
            session.toast = L("无法打开预览：服务端地址未就绪", "Can't open preview: server address unavailable")
            return
        }
        let viewer = ArtifactViewerContent(
            reference: target,
            url: url,
            onClose: { [weak presenter] in presenter?.dismiss(animated: true) }
        )
        .dynamicTypeSize(dynamicTypeSize)
        let host = UIHostingController(rootView: viewer)
        host.modalPresentationStyle = .pageSheet
        host.sheetPresentationController?.prefersGrabberVisible = true
        presenter.present(host, animated: true)
    }

    /// 图片：原生图片预览（远程 HTTP 地址由预览页经 ArtifactMediaCache 下载并后台解码）
    private static func presentImage(
        reference: ArtifactReference,
        meta: ArtifactMeta?,
        serverId: String,
        session: EngineSession
    ) {
        let target = resolvedFileReference(reference, meta: meta)
        guard let url = session.resolveArtifactHTTPURL(for: target) else {
            session.toast = L("无法打开图片：服务端地址未就绪", "Can't open image: server address unavailable")
            return
        }
        let title = meta?.title ?? reference.id
        RemoteMedia.presentImagePreview(
            items: [ImagePreviewItem(id: reference.canonicalURLString, url: url, title: title, serverId: serverId)],
            startIndex: 0,
            remoteFiles: session.remoteFiles
        )
    }

    /// 视频：原生 AVPlayerViewController Sheet 直接播放 HTTP 地址
    private static func presentVideo(
        reference: ArtifactReference,
        meta: ArtifactMeta?,
        session: EngineSession,
        from presenter: UIViewController,
        dynamicTypeSize: DynamicTypeSize
    ) {
        let target = resolvedFileReference(reference, meta: meta)
        guard let url = session.resolveArtifactHTTPURL(for: target) else {
            session.toast = L("无法播放视频：服务端地址未就绪", "Can't play video: server address unavailable")
            return
        }
        let sheet = ArtifactVideoPlayerSheet(
            id: reference.canonicalURLString,
            url: url,
            title: meta?.title ?? reference.id,
            onClose: { [weak presenter] in presenter?.dismiss(animated: true) }
        )
        .dynamicTypeSize(dynamicTypeSize)
        let host = UIHostingController(rootView: sheet)
        host.modalPresentationStyle = .pageSheet
        host.sheetPresentationController?.prefersGrabberVisible = true
        presenter.present(host, animated: true)
    }

    /// 未知类型：下载到本地缓存后交给系统预览 / 分享
    private static func presentFileFallback(
        reference: ArtifactReference,
        meta: ArtifactMeta?,
        serverId: String,
        session: EngineSession
    ) {
        let target = resolvedFileReference(reference, meta: meta)
        guard let url = session.resolveArtifactHTTPURL(for: target) else {
            session.toast = L("无法打开内容：服务端地址未就绪", "Can't open content: server address unavailable")
            return
        }
        let title = meta?.title ?? reference.id
        Task { @MainActor in
            guard let localURL = await ArtifactMediaCache.localURL(for: url, serverId: serverId) else {
                session.toast = L("无法打开「\(title)」", "Can't open \"\(title)\"")
                return
            }
            RemoteMedia.previewLocal(localURL, displayName: title)
        }
    }

    /// 解析制品资源引用：显式带资源路径时原样使用，否则优先取指定版本入口文件
    private static func resolvedFileReference(_ reference: ArtifactReference, meta: ArtifactMeta?) -> ArtifactReference {
        if reference.assetPath != nil { return reference }
        if let fileRef = meta?.fileReference(version: reference.version) { return fileRef }
        return reference
    }
}
