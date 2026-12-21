import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import QuickLookUI
import SwiftUI

/// macOS 生成内容窗口控制器：从聊天页「更多」进入，按 Bot 汇总展示生成的网页 / 图片 / 视频（与 iOS 生成内容页同构）
@MainActor
final class GeneratedContentWindowController {
    static let shared = GeneratedContentWindowController()

    /// 窗口默认尺寸
    private static let defaultSize = NSSize(width: 860, height: 680)
    /// 窗口最小尺寸
    private static let minSize = NSSize(width: 460, height: 420)
    /// 窗口位置与尺寸持久化键名
    private static let frameAutosaveName = "LuluBotGeneratedContentWindowFrame"

    private let window = ManagedWindow<GeneratedContentWindowRoot>(
        toolbarIdentifier: "LuluBotGeneratedContentToolbar",
        frameAutosaveName: GeneratedContentWindowController.frameAutosaveName,
        minSize: GeneratedContentWindowController.minSize,
        initialSize: GeneratedContentWindowController.defaultSize
    )
    /// 每次打开递增，驱动页面重建搜索词与筛选等状态
    private var openRevision = 0

    private init() {}

    /// 打开（或复用）生成内容窗口；filter 为 nil 时汇总全部 Bot
    func open(state: AppState, filter: GeneratedContentBotFilter?) {
        openRevision += 1
        let title: String
        if let filter {
            title = L("\(filter.botName) 的生成内容", "\(filter.botName)'s Generated Content")
        } else {
            title = L("生成内容", "Generated Content")
        }
        window.show(
            title: title,
            rootView: GeneratedContentWindowRoot(state: state, filter: filter, revision: openRevision)
        )
    }
}

/// 生成内容窗口根视图：按打开序号重建页面状态
struct GeneratedContentWindowRoot: View {
    let state: AppState
    let filter: GeneratedContentBotFilter?
    let revision: Int

    var body: some View {
        GeneratedContentMacView(state: state, filter: filter)
            .id(revision)
    }
}

/// 生成内容页（macOS）：自适应卡片网格展示网页 / 图片 / 视频及扩展类型，支持顶部搜索、类型筛选、右键菜单与删除
struct GeneratedContentMacView: View {
    /// 卡片最小宽度（窗口宽度变化时自动决定列数）
    private static let cardMinWidth: CGFloat = 190
    /// 搜索框最大宽度
    private static let searchMaxWidth: CGFloat = 320
    /// 加载中骨架卡片数量
    private static let skeletonCount = 6

    @Bindable var state: AppState
    let filter: GeneratedContentBotFilter?

    @State private var model: GeneratedContentModel
    @State private var pendingDelete: GeneratedContentEntry?
    @State private var errorMessage: String?

    init(state: AppState, filter: GeneratedContentBotFilter?) {
        self.state = state
        self.filter = filter
        _model = State(initialValue: GeneratedContentModel(pool: state.pool, filter: filter))
    }

    private var columns: [GridItem] {
        [GridItem(.adaptive(minimum: Self.cardMinWidth), spacing: DS.Spacing.lg)]
    }

    var body: some View {
        let entries = model.visibleEntries
        VStack(spacing: 0) {
            toolbar
            ZStack {
                ScrollView {
                    if model.isWaitingForSnapshot && model.allEntries.isEmpty {
                        skeletonGrid
                    } else if !entries.isEmpty {
                        contentGrid(entries)
                    }
                }
                if !model.isWaitingForSnapshot && entries.isEmpty {
                    emptyState
                }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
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
        .alert(
            L("无法打开", "Can't Open"),
            isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )
        ) {
            Button(L("好", "OK"), role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    // MARK: - 顶部搜索与筛选

    private var toolbar: some View {
        HStack(spacing: DS.Spacing.md) {
            HStack(spacing: DS.Spacing.sm) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField(L("搜索标题、描述", "Search title, description"), text: $model.searchText)
                    .textFieldStyle(.plain)
            }
            .padding(.horizontal, DS.Spacing.lg)
            .padding(.vertical, DS.Spacing.sm)
            .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
            .frame(maxWidth: Self.searchMaxWidth)

            Spacer(minLength: DS.Spacing.md)

            NativeMenuButton(
                icon: .systemImage("line.3.horizontal.decrease"),
                iconSize: DS.FontSize.xl,
                hitSize: DS.Control.smallIconButtonSize,
                accessibilityLabel: L("筛选", "Filter"),
                help: L("按类型筛选", "Filter by Type")
            ) {
                kindFilterMenu
            }
        }
        .padding(.horizontal, DS.Spacing.xxl)
        .padding(.vertical, DS.Spacing.lg)
    }

    /// 类型筛选菜单：各档位带当前搜索条件下的数量与选中对勾
    private var kindFilterMenu: MenuModel {
        MenuModel(elements: GeneratedContentKindFilter.allCases.map { option in
            .action(
                title: "\(option.title) \(model.count(for: option))",
                icon: .systemImage(option.symbolName),
                isChecked: model.selectedKind == option
            ) {
                model.selectedKind = option
            }
        })
    }

    // MARK: - 网格与骨架

    private func contentGrid(_ entries: [GeneratedContentEntry]) -> some View {
        LazyVGrid(columns: columns, spacing: DS.Spacing.lg) {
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
        LazyVGrid(columns: columns, spacing: DS.Spacing.lg) {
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
    private var emptyState: some View {
        if model.connections.isEmpty {
            ContentUnavailableView(
                L("未连接服务器", "Not Connected"),
                systemImage: ServerIcon.server.symbolName,
                description: Text(L("连接服务器后，这里会汇总生成的网页、图片和视频。", "Connect a server to see generated web pages, images, and videos here."))
            )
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
        case .image, .video, .file:
            openFile(entry)
        }
    }

    /// 网页：打开应用内网页预览窗口（与聊天里点开网页卡片一致）
    private func openWeb(_ entry: GeneratedContentEntry, version: Int?) {
        let ref = entry.meta.webReference(version: version)
        guard let url = entry.connection.session.resolveGeneratedContentHTTPURL(for: ref) else {
            errorMessage = L("无法打开预览：服务端地址未就绪", "Can't open preview: server address unavailable")
            return
        }
        ArtifactWindowController.shared.open(reference: ref, url: url)
    }

    /// 图片 / 视频 / 未知类型：下载到本地缓存后走系统快速查看（图片查看、视频播放与文件预览）
    private func openFile(_ entry: GeneratedContentEntry) {
        guard let ref = entry.meta.fileReference(),
              let url = entry.connection.session.resolveGeneratedContentHTTPURL(for: ref) else {
            errorMessage = L("无法打开内容：服务端地址未就绪", "Can't open content: server address unavailable")
            return
        }
        let title = entry.meta.title
        Task { @MainActor in
            guard let localURL = await GeneratedContentMediaCache.localURL(for: url) else {
                errorMessage = L("无法打开「\(title)」", "Can't open \"\(title)\"")
                return
            }
            QuickLookPresenter.shared.preview(url: localURL, isLocal: true)
        }
    }

    // MARK: - 右键菜单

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
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(entry.meta.canonicalURLString, forType: .string)
            })
        }
        elements.append(.separator)
        elements.append(.action(title: L("删除", "Delete"), icon: .systemImage("trash"), role: .destructive) {
            pendingDelete = entry
        })
        return MenuModel(elements: elements)
    }
}
