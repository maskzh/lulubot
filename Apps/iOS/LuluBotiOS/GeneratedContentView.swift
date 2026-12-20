import LuluBotClient
import LuluBotCore
import LuluBotDesign
import Observation
import SwiftUI
import UIKit

/// 按 Bot 过滤生成内容列表的限定条件（从聊天页「更多」进入时只展示该 Bot 的生成内容）
struct GeneratedContentBotFilter: Equatable {
    /// 所属服务器连接标识
    let serverId: String
    /// Bot 标识
    let botId: String
    /// Bot 名称（列表标题与空态文案展示）
    let botName: String
}

/// 类型筛选档位：固定三类已知内容，未知类型在「全部」中展示
enum GeneratedContentKindFilter: String, CaseIterable, Identifiable {
    case all
    case web
    case image
    case video

    var id: String { rawValue }

    var kind: String? {
        switch self {
        case .all: return nil
        case .web: return GeneratedContentKind.web
        case .image: return GeneratedContentKind.image
        case .video: return GeneratedContentKind.video
        }
    }

    var title: String {
        switch self {
        case .all: return L("全部", "All")
        case .web: return L("网页", "Web")
        case .image: return L("图片", "Images")
        case .video: return L("视频", "Videos")
        }
    }

    /// 筛选菜单选项图标（SF Symbol 名称）
    var symbolName: String {
        switch self {
        case .all: return "square.grid.2x2"
        case .web: return "globe"
        case .image: return "photo"
        case .video: return "video"
        }
    }
}

/// 生成内容页状态模型：搜索词、类型筛选与跨服汇总过滤，由原生页面持有，顶栏筛选菜单、搜索框与内容网格共用
@MainActor
@Observable
final class GeneratedContentModel {
    /// 所属状态层（提供多服务器连接与快照）
    let state: MobileState
    /// 按 Bot 限定的条件（nil 表示汇总全部）
    let filter: GeneratedContentBotFilter?
    /// 搜索框实时输入
    var searchText = ""
    /// 当前选中的类型筛选
    var selectedKind: GeneratedContentKindFilter = .all

    init(state: MobileState, filter: GeneratedContentBotFilter?) {
        self.state = state
        self.filter = filter
    }

    /// 是否展示服务器名（按 Bot 限定时只来自单台服务器，不展示）
    var showsServerName: Bool { filter == nil && state.connections.count >= 2 }

    /// 是否展示 Bot 名（跨 Bot 汇总时才需要）
    var showsBotName: Bool { filter == nil }

    /// 是否仍在等待首份快照（展示骨架卡片）
    var isWaitingForSnapshot: Bool {
        if state.connections.isEmpty { return false }
        if let filter {
            guard let connection = state.connections.first(where: { $0.id == filter.serverId }) else { return false }
            return !connection.session.mirror.hasLoadedSnapshot
        }
        return state.connections.contains { !$0.session.mirror.hasLoadedSnapshot }
    }

    /// 跨服务器汇总后的全量生成内容（按最近更新时间倒序）
    var allEntries: [GeneratedContentEntry] {
        state.connections.flatMap { connection in
            if let filter, connection.id != filter.serverId { return [GeneratedContentEntry]() }
            let serverName = connection.displayName
            return connection.session.mirror.generatedContents.compactMap { meta in
                if let filter {
                    // 优先按 botId 精确匹配；历史数据缺 botId 时退回按 botName 匹配
                    let matches = meta.botId.map { $0 == filter.botId } ?? (meta.botName == filter.botName)
                    guard matches else { return nil }
                }
                return GeneratedContentEntry(
                    id: "\(connection.id)::\(meta.id)",
                    serverId: connection.id,
                    serverName: serverName,
                    connection: connection,
                    meta: meta
                )
            }
        }
        .sorted { $0.meta.updatedAt > $1.meta.updatedAt }
    }

    /// 去除首尾空白后的搜索词（空态判定用）
    var trimmedSearchText: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 搜索过滤后的内容（未按类型 chip 筛选）
    var searchMatchedEntries: [GeneratedContentEntry] {
        let query = trimmedSearchText.lowercased()
        guard !query.isEmpty else { return allEntries }
        return allEntries.filter { entry in
            entry.meta.title.lowercased().contains(query)
                || entry.meta.id.lowercased().contains(query)
                || (entry.meta.description?.lowercased().contains(query) ?? false)
                || (entry.meta.botName?.lowercased().contains(query) ?? false)
                || (showsServerName && entry.serverName.lowercased().contains(query))
        }
    }

    /// 再按类型 chip 过滤后的待展示内容
    var visibleEntries: [GeneratedContentEntry] {
        guard let kind = selectedKind.kind else { return searchMatchedEntries }
        return searchMatchedEntries.filter { $0.meta.kind == kind }
    }

    /// 指定类型在当前搜索条件下的数量（「全部」为搜索命中总数）
    func count(for option: GeneratedContentKindFilter) -> Int {
        guard let kind = option.kind else { return searchMatchedEntries.count }
        return searchMatchedEntries.filter { $0.meta.kind == kind }.count
    }

}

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
        if model.state.connections.isEmpty {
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
