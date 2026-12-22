import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI
import UIKit

/// 生成内容页内容：双列卡片网格展示网页 / 图片 / 视频及扩展类型，支持预览、长按菜单与删除；
/// 滚动视图从页面顶部全屏延伸（内容可滚到导航栏下方，由系统 scroll edge effect 虚化），搜索框按需展开在顶栏下方
struct GeneratedContentView: View {
    /// 双列卡片网格列定义
    private static let columns = [
        GridItem(.flexible(), spacing: DS.Spacing.lg),
        GridItem(.flexible(), spacing: DS.Spacing.lg),
    ]
    /// 加载中骨架卡片数量
    private static let skeletonCount = 6

    let model: GeneratedContentModel
    let onOpenSettings: () -> Void

    @State private var webPreviewTarget: WebPreviewTarget?
    @State private var videoTarget: VideoPreviewTarget?
    @State private var pendingDelete: GeneratedContentEntry?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// 网页预览弹窗目标（支持指定历史版本）
    private struct WebPreviewTarget: Identifiable {
        let id: String
        let reference: ArtifactReference
        let url: URL
    }

    /// 视频播放弹窗目标
    private struct VideoPreviewTarget: Identifiable {
        let id: String
        let url: URL
        let title: String
    }

    var body: some View {
        let entries = model.visibleEntries
        ZStack {
            ScrollView {
                if model.isWaitingForSnapshot && model.allEntries.isEmpty {
                    skeletonGrid
                } else if !entries.isEmpty {
                    contentGrid(entries)
                }
            }
            .scrollDismissesKeyboard(.immediately)
            .scrollEdgeEffectStyle(.soft, for: .top)
            if !model.isWaitingForSnapshot && entries.isEmpty {
                emptyOverlay
            }
        }
        .sheet(item: $webPreviewTarget) { target in
            ArtifactViewerContent(
                reference: target.reference,
                url: target.url,
                onClose: { webPreviewTarget = nil }
            )
            .dynamicTypeSize(dynamicTypeSize)
            .presentationDragIndicator(.visible)
        }
        .sheet(item: $videoTarget) { target in
            GeneratedVideoPlayerSheet(
                id: target.id,
                url: target.url,
                title: target.title,
                onClose: { videoTarget = nil }
            )
            .dynamicTypeSize(dynamicTypeSize)
            .presentationDragIndicator(.visible)
        }
        .alert(
            L("删除生成内容？", "Delete Generated Content?"),
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            ),
            presenting: pendingDelete
        ) { entry in
            Button(L("删除", "Delete"), role: .destructive) {
                entry.connection.session.perform(.deleteGeneratedContent(id: entry.meta.id))
                pendingDelete = nil
            }
            Button(L("取消", "Cancel"), role: .cancel) {
                pendingDelete = nil
            }
        } message: { entry in
            Text(L("将永久删除「\(entry.meta.title)」及其全部历史版本。", "Permanently delete \"\(entry.meta.title)\" and all its versions."))
        }
    }

    // MARK: - 网格与骨架

    private func contentGrid(_ entries: [GeneratedContentEntry]) -> some View {
        LazyVGrid(columns: Self.columns, spacing: DS.Spacing.lg) {
            ForEach(entries) { entry in
                Button {
                    open(entry)
                } label: {
                    GeneratedContentCard(
                        entry: entry,
                        showsServerName: model.showsServerName,
                        showsBotName: model.showsBotName
                    )
                }
                .buttonStyle(.plain)
                .nativeContextActions(cornerRadius: DS.Radius.xl) {
                    contextMenu(for: entry)
                }
            }
        }
        .padding(.horizontal, DS.Spacing.xxl)
        .padding(.top, DS.Spacing.xl)
        .padding(.bottom, DS.Spacing.xxxl)
    }

    private var skeletonGrid: some View {
        LazyVGrid(columns: Self.columns, spacing: DS.Spacing.lg) {
            ForEach(0..<Self.skeletonCount, id: \.self) { _ in
                GeneratedContentSkeletonCard()
            }
        }
        .padding(.horizontal, DS.Spacing.xxl)
        .padding(.top, DS.Spacing.xl)
        .padding(.bottom, DS.Spacing.xxxl)
        .redacted(reason: .placeholder)
        .allowsHitTesting(false)
    }

    // MARK: - 空态

    @ViewBuilder
    private var emptyOverlay: some View {
        if model.pool.connections.isEmpty {
            ContentUnavailableView {
                Label(L("未连接服务器", "Not Connected"), systemImage: ServerSettingsView.symbolName)
            } description: {
                Text(L("前往设置连接一台电脑后，这里会汇总生成的网页、图片和视频。", "Connect a computer in Settings to see generated web pages, images, and videos here."))
            } actions: {
                Button(L("去设置", "Open Settings"), action: onOpenSettings)
                    .buttonStyle(.borderedProminent)
            }
        } else if !model.trimmedSearchText.isEmpty {
            ContentUnavailableView.search(text: model.searchText)
        } else if let filter = model.filter {
            ContentUnavailableView(
                L("暂无生成内容", "No Generated Content"),
                systemImage: "square.grid.2x2",
                description: Text(L("\(filter.botName) 还没有生成内容。", "\(filter.botName) hasn't generated any content yet."))
            )
        } else {
            ContentUnavailableView(
                L("暂无生成内容", "No Generated Content"),
                systemImage: "square.grid.2x2",
                description: Text(L("让 Bot 生成的网页、图片或视频会自动汇总到这里。", "Web pages, images, and videos generated by Bots will appear here."))
            )
        }
    }

    // MARK: - 按 kind 分派点击行为

    private func open(_ entry: GeneratedContentEntry) {
        switch GeneratedContentPresentation(kind: entry.meta.kind) {
        case .web:
            openWeb(entry, version: nil)
        case .image:
            openImage(entry)
        case .video:
            openVideo(entry)
        case .file:
            openFileFallback(entry)
        }
    }

    private func openWeb(_ entry: GeneratedContentEntry, version: Int?) {
        let ref = entry.meta.webReference(version: version)
        guard let url = entry.connection.session.resolveGeneratedContentHTTPURL(for: ref) else {
            entry.connection.session.toast = L("无法打开预览：服务端地址未就绪", "Can't open preview: server address unavailable")
            return
        }
        webPreviewTarget = WebPreviewTarget(id: "\(entry.id)::\(version ?? 0)", reference: ref, url: url)
    }

    /// 图片卡：复用原生多图预览，传当前列表中同一批图片支持左右翻页
    private func openImage(_ entry: GeneratedContentEntry) {
        let imageEntries = model.visibleEntries.filter {
            GeneratedContentPresentation(kind: $0.meta.kind) == .image
        }
        var items: [ImagePreviewItem] = []
        var startIndex: Int?
        for candidate in imageEntries {
            guard let ref = candidate.meta.fileReference(),
                  let url = candidate.connection.session.resolveGeneratedContentHTTPURL(for: ref) else { continue }
            if candidate.id == entry.id {
                startIndex = items.count
            }
            items.append(ImagePreviewItem(id: candidate.id, url: url, title: candidate.meta.title))
        }
        guard let startIndex, !items.isEmpty else {
            entry.connection.session.toast = L("无法打开图片：服务端地址未就绪", "Can't open image: server address unavailable")
            return
        }
        RemoteMedia.presentImagePreview(
            items: items,
            startIndex: startIndex,
            remoteFiles: entry.connection.session.remoteFiles
        )
    }

    /// 视频卡：应用内 AVPlayer 直接播放内容 HTTP 地址（服务端支持 Range 拖动）
    private func openVideo(_ entry: GeneratedContentEntry) {
        guard let ref = entry.meta.fileReference(),
              let url = entry.connection.session.resolveGeneratedContentHTTPURL(for: ref) else {
            entry.connection.session.toast = L("无法播放视频：服务端地址未就绪", "Can't play video: server address unavailable")
            return
        }
        videoTarget = VideoPreviewTarget(id: entry.id, url: url, title: entry.meta.title)
    }

    /// 未知类型兜底：下载到本地缓存后用现有系统预览 / 分享打开
    private func openFileFallback(_ entry: GeneratedContentEntry) {
        guard let ref = entry.meta.fileReference(),
              let url = entry.connection.session.resolveGeneratedContentHTTPURL(for: ref) else {
            entry.connection.session.toast = L("无法打开内容：服务端地址未就绪", "Can't open content: server address unavailable")
            return
        }
        let title = entry.meta.title
        let session = entry.connection.session
        Task { @MainActor in
            guard let localURL = await GeneratedContentMediaCache.localURL(for: url) else {
                session.toast = L("无法打开「\(title)」", "Can't open \"\(title)\"")
                return
            }
            RemoteMedia.previewLocal(localURL, displayName: title)
        }
    }

    // MARK: - 长按菜单

    private func contextMenu(for entry: GeneratedContentEntry) -> MenuModel {
        let presentation = GeneratedContentPresentation(kind: entry.meta.kind)
        var elements: [MenuElement] = [
            .action(
                title: presentation == .web ? L("打开预览", "Open Preview") : L("打开", "Open"),
                icon: .systemImage(presentation.symbolName)
            ) {
                open(entry)
            },
        ]
        if presentation == .web {
            if entry.meta.versions.count > 1 {
                let versionElements = entry.meta.versions
                    .sorted { $0.version > $1.version }
                    .map { item in
                        MenuElement.action(
                            title: "v\(item.version) · \(item.createdAt.formatted(date: .abbreviated, time: .shortened))"
                        ) {
                            openWeb(entry, version: item.version)
                        }
                    }
                elements.append(.submenu(
                    title: L("历史版本", "Version History"),
                    icon: .systemImage("clock.arrow.circlepath"),
                    elements: versionElements
                ))
            }
            elements.append(.action(title: L("复制链接", "Copy Link"), icon: .systemImage("link")) {
                UIPasteboard.general.string = entry.meta.canonicalURLString
                entry.connection.session.toast = L("已复制网页链接", "Web link copied")
            })
        }
        elements.append(.separator)
        elements.append(.action(title: L("删除", "Delete"), icon: .systemImage("trash"), role: .destructive) {
            pendingDelete = entry
        })
        return MenuModel(elements: elements)
    }
}
