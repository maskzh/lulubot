import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 制品页（macOS）：自适应卡片网格展示网页 / 图片 / 视频及扩展类型，支持右键菜单与删除；
/// 与侧栏共用同一份 ArtifactModel，类型与服务器筛选唯一收口到侧栏
struct ArtifactsMacView: View {
    /// 卡片最小宽度（窗口宽度变化时自动决定列数）
    private static let cardMinWidth: CGFloat = 190
    /// 加载中骨架卡片数量
    private static let skeletonCount = 6
    /// 滚动区顶部留白：让出标题栏原生拖动区域，同时保持第一行卡片不贴顶（与聊天页顶部渐隐区同高）
    private static let scrollTopInset: CGFloat = WindowLayout.topFadeHeight

    @Bindable var state: AppState

    @State private var pendingDelete: ArtifactEntry<ConversationModels>?
    @State private var errorMessage: String?

    private var model: ArtifactModel<ConversationModels> { state.artifactModel }

    private var columns: [GridItem] {
        [GridItem(.adaptive(minimum: Self.cardMinWidth), spacing: DS.Spacing.lg, alignment: .top)]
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
            .padding(.top, Self.scrollTopInset)
            if !model.isWaitingForSnapshot && entries.isEmpty {
                emptyState
            }
        }
        .background {
            DS.Surface.pageBackground.allowsHitTesting(false)
        }
        .onChange(of: state.homeFilter.selectedServerId, initial: true) { _, _ in
            state.syncArtifactServerFilter()
        }
        .onChange(of: state.sortedConnections.map(\.id), initial: true) { _, _ in
            state.reconcileServerFilter()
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

    // MARK: - 网格与骨架

    private func contentGrid(_ entries: [ArtifactEntry<ConversationModels>]) -> some View {
        LazyVGrid(columns: columns, spacing: DS.Spacing.lg) {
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
        .padding(.bottom, DS.Spacing.xxxl)
    }

    private var skeletonGrid: some View {
        LazyVGrid(columns: columns, spacing: DS.Spacing.lg) {
            ForEach(0..<Self.skeletonCount, id: \.self) { _ in
                ArtifactSkeletonCard()
            }
        }
        .padding(.horizontal, DS.Spacing.xxl)
        .padding(.bottom, DS.Spacing.xxxl)
        .redacted(reason: .placeholder)
        .allowsHitTesting(false)
    }

    // MARK: - 空态

    @ViewBuilder
    private var emptyState: some View {
        if model.connections.isEmpty {
            ContentUnavailableView(
                L("未连接服务端", "Not Connected"),
                systemImage: ServerIcon.cloud.symbolName,
                description: Text(L("连接服务端后查看制品。", "Connect a server to view artifacts."))
            )
        } else if state.activeServerFilterId != nil {
            ContentUnavailableView(
                L("暂无制品", "No Artifacts"),
                systemImage: "line.3.horizontal.decrease.circle",
                description: Text(L("切换筛选查看其他服务端", "Switch filter to view other servers"))
            )
        } else if model.selectedKind != .all {
            ContentUnavailableView(
                L("暂无\(model.selectedKind.title)", "No \(model.selectedKind.title)"),
                systemImage: model.selectedKind.symbolName,
                description: Text(L("切换筛选查看其他类型", "Switch filter to view other types"))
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

    private func open(_ entry: ArtifactEntry<ConversationModels>) {
        MacArtifactOpener.open(entry) { message in
            errorMessage = message
        }
    }

    // MARK: - 右键菜单

    private func contextMenu(for entry: ArtifactEntry<ConversationModels>) -> MenuModel {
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
                            MacArtifactOpener.openWeb(entry, version: item.version) { message in
                                errorMessage = message
                            }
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
                entry.connection.session.toast = L("已复制网页链接", "Link Copied")
            })
        }
        elements.append(.separator)
        elements.append(.action(title: L("删除", "Delete"), icon: .systemImage("trash"), role: .destructive) {
            pendingDelete = entry
        })
        return MenuModel(elements: elements)
    }
}
