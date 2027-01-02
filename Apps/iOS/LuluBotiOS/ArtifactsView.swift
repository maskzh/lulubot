import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI
import UIKit

/// 制品页内容：双列卡片网格展示网页 / 图片 / 视频及扩展类型，支持预览、长按菜单与删除；
/// 根页位于首页「制品」Tab，类型筛选与服务器筛选合并进右上角「更多」原生菜单的「筛选」子菜单，底部不挂工具栏
struct ArtifactsView: View {
    /// 双列卡片网格列定义
    private static let columns = [
        GridItem(.flexible(), spacing: DS.Spacing.lg, alignment: .top),
        GridItem(.flexible(), spacing: DS.Spacing.lg, alignment: .top),
    ]

    @Bindable var state: MobileState
    @Bindable var filter: HomeFilterState
    let model: ArtifactModel<ConversationModels>
    let onOpenSettings: () -> Void

    @State private var webPreviewTarget: WebPreviewTarget?
    @State private var videoTarget: VideoPreviewTarget?
    @State private var pendingDelete: ArtifactEntry<ConversationModels>?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// 网页预览弹窗目标（支持指定历史版本）
    private struct WebPreviewTarget: Identifiable {
        let id: String
        let serverId: String
        let reference: ArtifactReference
        let url: URL
    }

    /// 视频播放弹窗目标
    private struct VideoPreviewTarget: Identifiable {
        let id: String
        let serverId: String
        let url: URL
        let title: String
    }

    private var connections: [ServerConnection<ConversationModels>] { state.connections }

    /// 实际生效的服务器筛选：所选服务器已不在连接中时回退到全部
    private var activeServerFilterId: String? {
        filter.activeServerId(in: connections)
    }

    var body: some View {
        let entries = model.visibleEntries
        ZStack {
            if state.clientPreferences.artifactLayout == .list, !entries.isEmpty {
                entryList(entries)
            } else {
                ScrollView {
                    if model.isWaitingForSnapshot && model.allEntries.isEmpty {
                        skeletonGrid
                    } else if !entries.isEmpty {
                        contentGrid(entries)
                    }
                }
                .scrollDismissesKeyboard(.immediately)
                .scrollEdgeEffectStyle(.soft, for: .top)
            }
            if !model.isWaitingForSnapshot && entries.isEmpty {
                emptyOverlay
            }
        }
        .onChange(of: connections.map(\.id), initial: true) { _, ids in
            filter.reconcile(with: connections)
            model.selectedServerId = activeServerFilterId
            // 当前预览制品所属服务器已移除时自动关闭弹窗，避免保留失效连接
            if let target = webPreviewTarget, !ids.contains(target.serverId) {
                webPreviewTarget = nil
            }
            if let target = videoTarget, !ids.contains(target.serverId) {
                videoTarget = nil
            }
        }
        .onChange(of: filter.selectedServerId, initial: true) { _, _ in
            model.selectedServerId = activeServerFilterId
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
            ArtifactVideoPlayerSheet(
                url: target.url,
                serverId: target.serverId,
                title: target.title,
                onClose: { videoTarget = nil }
            )
            .dynamicTypeSize(dynamicTypeSize)
            .presentationDragIndicator(.visible)
        }
        .artifactDeleteAlert(pendingDelete: $pendingDelete)
    }

    // MARK: - 列表、网格与骨架

    /// 列表形态：与对话列表同为原生 `.plain` 通栏列表（系统分隔线、按下高亮、长按菜单宿主），首行上方与末行下方不画分隔线
    private func entryList(_ entries: [ArtifactEntry<ConversationModels>]) -> some View {
        List {
            ForEach(entries) { entry in
                let separatorEdges: VerticalEdge.Set = entry.id == entries.first?.id
                    ? .top : (entry.id == entries.last?.id ? .bottom : [])
                Button {
                    open(entry)
                } label: {
                    ArtifactCard(entry: entry, showsBotName: model.showsBotName, layout: .list, showsSeparator: false)
                }
                .tint(.primary)
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden, edges: separatorEdges)
                .listRowBackground(DS.Surface.pageBackground)
                .nativeContextActions(cornerRadius: 0, preview: { expandedPreview(for: entry) }) {
                    contextMenu(for: entry)
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(DS.Surface.pageBackground)
        .scrollDismissesKeyboard(.immediately)
        .scrollEdgeEffectStyle(.soft, for: .top)
    }

    private func contentGrid(_ entries: [ArtifactEntry<ConversationModels>]) -> some View {
        LazyVGrid(columns: Self.columns, spacing: DS.Spacing.lg) {
            ForEach(entries) { entry in
                Button {
                    open(entry)
                } label: {
                    ArtifactCard(entry: entry, showsBotName: model.showsBotName)
                }
                .buttonStyle(.plain)
                .nativeContextActions(cornerRadius: DS.Radius.xl) {
                    contextMenu(for: entry)
                }
            }
        }
        .modifier(ArtifactContentInsets(layout: .grid))
        .padding(.top, DS.Spacing.xl)
    }

    /// 列表行长按展开的预览：放大的网格卡片（方形封面 + 标题）
    private func expandedPreview(for entry: ArtifactEntry<ConversationModels>) -> AnyView {
        AnyView(
            ArtifactCard(entry: entry, showsBotName: model.showsBotName, layout: .grid)
                .padding(DS.Spacing.lg)
                .frame(width: DS.Layout.contextPreviewWidth)
                .background(DS.Surface.pageBackground)
        )
    }

    private var skeletonGrid: some View {
        let layout = state.clientPreferences.artifactLayout
        return ArtifactLayoutContainer(layout: layout, columns: Self.columns) {
            ForEach(0..<ArtifactSkeletonCard.count(for: layout), id: \.self) { _ in
                ArtifactSkeletonCard(layout: layout)
            }
        }
        .modifier(ArtifactContentInsets(layout: layout))
        .padding(.top, DS.Spacing.xl)
        .redacted(reason: .placeholder)
        .allowsHitTesting(false)
    }

    // MARK: - 空态

    private var emptyOverlay: some View {
        ArtifactEmptyStateView(
            hasConnections: !connections.isEmpty,
            activeServerFilterId: activeServerFilterId,
            selectedKind: model.selectedKind,
            disconnectedSymbol: ServerSettingsView.symbolName,
            onConnectServer: onOpenSettings
        )
    }

    // MARK: - 按 kind 分派点击行为

    private func open(_ entry: ArtifactEntry<ConversationModels>) {
        switch ArtifactPresentation(kind: entry.meta.kind) {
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

    private func openWeb(_ entry: ArtifactEntry<ConversationModels>, version: Int?) {
        let ref = entry.meta.webReference(version: version)
        guard let url = entry.connection.session.resolveArtifactHTTPURL(for: ref) else {
            entry.connection.session.toast = L("无法打开预览：服务端地址未就绪", "Can't open preview: server address unavailable")
            return
        }
        webPreviewTarget = WebPreviewTarget(id: "\(entry.id)::\(version ?? 0)", serverId: entry.serverId, reference: ref, url: url)
    }

    /// 图片卡：复用系统 Quick Look 多图预览，传当前列表中同一批图片支持左右翻页
    private func openImage(_ entry: ArtifactEntry<ConversationModels>) {
        let imageEntries = model.visibleEntries.filter {
            ArtifactPresentation(kind: $0.meta.kind) == .image
        }
        var items: [ImagePreviewItem] = []
        var startIndex: Int?
        for candidate in imageEntries {
            guard let ref = candidate.meta.fileReference(),
                  let url = candidate.connection.session.resolveArtifactHTTPURL(for: ref) else { continue }
            if candidate.id == entry.id {
                startIndex = items.count
            }
            items.append(ImagePreviewItem(id: candidate.id, url: url, title: candidate.meta.title, serverId: candidate.serverId))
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
    private func openVideo(_ entry: ArtifactEntry<ConversationModels>) {
        guard let ref = entry.meta.fileReference(),
              let url = entry.connection.session.resolveArtifactHTTPURL(for: ref) else {
            entry.connection.session.toast = L("无法播放视频：服务端地址未就绪", "Can't play video: server address unavailable")
            return
        }
        videoTarget = VideoPreviewTarget(id: entry.id, serverId: entry.serverId, url: url, title: entry.meta.title)
    }

    /// 未知类型兜底：复用 ArtifactPreviewPresenter 下载到本地缓存后系统预览 / 分享
    private func openFileFallback(_ entry: ArtifactEntry<ConversationModels>) {
        ArtifactPreviewPresenter.presentFileFallback(
            reference: ArtifactReference(id: entry.meta.id),
            meta: entry.meta,
            serverId: entry.serverId,
            session: entry.connection.session
        )
    }

    // MARK: - 长按菜单

    private func contextMenu(for entry: ArtifactEntry<ConversationModels>) -> MenuModel {
        ArtifactCardMenu.model(
            for: entry,
            onOpen: { open(entry) },
            onOpenWebVersion: { openWeb(entry, version: $0) },
            onDelete: { pendingDelete = entry }
        )
    }
}
