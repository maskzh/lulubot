import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI
import UIKit

/// 制品页内容：双列卡片网格展示网页 / 图片 / 视频及扩展类型，支持预览、长按菜单与删除；
/// 根页位于首页「制品」Tab，类型筛选与服务器筛选合并进右上角「服务器 + 筛选」原生菜单，底部不挂工具栏
struct ArtifactsView: View {
    /// 双列卡片网格列定义
    private static let columns = [
        GridItem(.flexible(), spacing: DS.Spacing.lg),
        GridItem(.flexible(), spacing: DS.Spacing.lg),
    ]
    /// 加载中骨架卡片数量
    private static let skeletonCount = 6

    @Bindable var state: MobileState
    @Bindable var filter: HomeFilterState
    let model: ArtifactModel
    let onOpenSettings: () -> Void

    @State private var webPreviewTarget: WebPreviewTarget?
    @State private var videoTarget: VideoPreviewTarget?
    @State private var pendingDelete: ArtifactEntry?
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
    private var isMultiServer: Bool { connections.count >= 2 }

    /// 实际生效的服务器筛选：所选服务器已不在连接中时回退到全部
    private var activeServerFilterId: String? {
        guard let selectedServerId = filter.selectedServerId,
              connections.contains(where: { $0.id == selectedServerId }) else { return nil }
        return selectedServerId
    }

    /// 首页连接状态按钮展示的服务器图标：单服沿用该服务器图标，多服或未连接时使用云端图标
    private var homeServerIcon: ServerIcon {
        if connections.count == 1, let connection = connections.first {
            return state.icon(for: connection.address)
        }
        return .cloud
    }

    /// 顶部栏连接状态：单服沿用单连接状态，多服按汇总状态展示
    private var toolbarStatus: ServerConnectionStatus {
        if connections.count == 1, let connection = connections.first {
            return ServerConnectionStatus(session: connection.session)
        }
        return ServerConnectionStatus(sessions: connections.map(\.session))
    }

    var body: some View {
        // 订阅类型筛选变化，保证工具栏筛选按钮激活态随观察刷新
        let _ = model.selectedKind
        let _ = activeServerFilterId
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
        .background(
            BotListToolbarBridge(
                serverIcon: homeServerIcon,
                status: toolbarStatus,
                showsCreate: false,
                canCreate: false,
                showsFilter: !connections.isEmpty,
                isFilterActive: activeServerFilterId != nil || model.selectedKind != .all,
                onOpenSettings: onOpenSettings,
                createAction: nil,
                createAccessibilityLabel: L("新建", "New"),
                createMenu: { MenuModel(elements: []) },
                filterMenu: toolbarFilterMenu,
                showsMore: false,
                moreMenu: { MenuModel(elements: []) },
                showsServerStatus: true
            )
            .allowsHitTesting(false)
        )
        .onChange(of: connections.map(\.id), initial: true) { _, ids in
            if let selected = filter.selectedServerId, !ids.contains(selected) {
                filter.selectedServerId = nil
            }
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
                id: target.id,
                url: target.url,
                title: target.title,
                onClose: { videoTarget = nil }
            )
            .dynamicTypeSize(dynamicTypeSize)
            .presentationDragIndicator(.visible)
        }
        .alert(
            L("删除制品？", "Delete Artifact?"),
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            ),
            presenting: pendingDelete
        ) { entry in
            Button(L("删除", "Delete"), role: .destructive) {
                entry.connection.session.perform(.deleteArtifact(id: entry.meta.id))
                pendingDelete = nil
            }
            Button(L("取消", "Cancel"), role: .cancel) {
                pendingDelete = nil
            }
        } message: { entry in
            Text(L("将永久删除「\(entry.meta.title)」及其全部历史版本。", "Permanently delete \"\(entry.meta.title)\" and all its versions."))
        }
    }

    // MARK: - 顶栏筛选菜单（服务器 + 类型合并同一菜单分组）

    /// 筛选菜单：多服时先给服务器筛选分组，再给类型筛选分组（各档位带当前数量与选中对勾）
    private func toolbarFilterMenu() -> MenuModel {
        var elements: [MenuElement] = []
        if isMultiServer {
            let selected = activeServerFilterId
            var serverElements: [MenuElement] = [
                .action(
                    title: L("全部", "All"),
                    icon: .systemImage(ServerIcon.cloud.symbolName),
                    isChecked: selected == nil
                ) {
                    filter.selectedServerId = nil
                    model.selectedServerId = nil
                }
            ]
            for connection in connections {
                serverElements.append(.action(
                    title: state.serverTitle(for: connection.id),
                    icon: .systemImage(state.icon(for: connection.address).symbolName),
                    isChecked: selected == connection.id
                ) {
                    filter.selectedServerId = connection.id
                    model.selectedServerId = connection.id
                })
            }
            elements.append(.group(title: L("服务器", "Server"), serverElements))
        }
        let kindElements = ArtifactKindFilter.allCases.map { option in
            MenuElement.action(
                title: "\(option.title) \(model.count(for: option))",
                icon: .systemImage(option.symbolName),
                isChecked: model.selectedKind == option
            ) {
                model.selectedKind = option
            }
        }
        elements.append(.group(title: L("类型", "Type"), kindElements))
        return MenuModel(elements: elements)
    }

    // MARK: - 网格与骨架

    private func contentGrid(_ entries: [ArtifactEntry]) -> some View {
        LazyVGrid(columns: Self.columns, spacing: DS.Spacing.lg) {
            ForEach(entries) { entry in
                Button {
                    open(entry)
                } label: {
                    ArtifactCard(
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
                ArtifactSkeletonCard()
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
        if connections.isEmpty {
            ContentUnavailableView {
                Label(L("未连接服务端", "Not Connected"), systemImage: ServerSettingsView.symbolName)
            } description: {
                Text(L("连接服务端后查看制品。", "Connect a server to view artifacts."))
            } actions: {
                Button(L("连接服务端", "Connect Server"), action: onOpenSettings)
                    .buttonStyle(.borderedProminent)
            }
        } else if !model.trimmedSearchText.isEmpty {
            ContentUnavailableView.search(text: model.searchText)
        } else if activeServerFilterId != nil {
            ContentUnavailableView(
                L("暂无制品", "No Artifacts"),
                systemImage: "line.3.horizontal.decrease.circle",
                description: Text(L("切换筛选查看其他服务端", "Switch filter to view other servers"))
            )
        } else {
            ContentUnavailableView(
                L("暂无制品", "No Artifacts"),
                systemImage: "square.grid.2x2",
                description: Text(L("Bot 生成的网页、图片和视频会显示在这里。", "Web pages, images, and videos from Bots appear here."))
            )
        }
    }

    // MARK: - 按 kind 分派点击行为

    private func open(_ entry: ArtifactEntry) {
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

    private func openWeb(_ entry: ArtifactEntry, version: Int?) {
        let ref = entry.meta.webReference(version: version)
        guard let url = entry.connection.session.resolveArtifactHTTPURL(for: ref) else {
            entry.connection.session.toast = L("无法打开预览：服务端地址未就绪", "Can't open preview: server address unavailable")
            return
        }
        webPreviewTarget = WebPreviewTarget(id: "\(entry.id)::\(version ?? 0)", serverId: entry.serverId, reference: ref, url: url)
    }

    /// 图片卡：复用原生多图预览，传当前列表中同一批图片支持左右翻页
    private func openImage(_ entry: ArtifactEntry) {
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
    private func openVideo(_ entry: ArtifactEntry) {
        guard let ref = entry.meta.fileReference(),
              let url = entry.connection.session.resolveArtifactHTTPURL(for: ref) else {
            entry.connection.session.toast = L("无法播放视频：服务端地址未就绪", "Can't play video: server address unavailable")
            return
        }
        videoTarget = VideoPreviewTarget(id: entry.id, serverId: entry.serverId, url: url, title: entry.meta.title)
    }

    /// 未知类型兜底：下载到本地缓存后用现有系统预览 / 分享打开
    private func openFileFallback(_ entry: ArtifactEntry) {
        guard let ref = entry.meta.fileReference(),
              let url = entry.connection.session.resolveArtifactHTTPURL(for: ref) else {
            entry.connection.session.toast = L("无法打开内容：服务端地址未就绪", "Can't open content: server address unavailable")
            return
        }
        let title = entry.meta.title
        let session = entry.connection.session
        let serverId = entry.serverId
        Task { @MainActor in
            guard let localURL = await ArtifactMediaCache.localURL(for: url, serverId: serverId) else {
                session.toast = L("无法打开「\(title)」", "Can't open \"\(title)\"")
                return
            }
            RemoteMedia.previewLocal(localURL, displayName: title)
        }
    }

    // MARK: - 长按菜单

    private func contextMenu(for entry: ArtifactEntry) -> MenuModel {
        let presentation = ArtifactPresentation(kind: entry.meta.kind)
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
