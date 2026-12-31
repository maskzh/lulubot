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

    private var emptyState: some View {
        ArtifactEmptyStateView(
            hasConnections: !model.connections.isEmpty,
            activeServerFilterId: state.activeServerFilterId,
            selectedKind: model.selectedKind
        )
    }

    // MARK: - 按 kind 分派点击行为

    private func open(_ entry: ArtifactEntry<ConversationModels>) {
        MacArtifactOpener.open(entry) { message in
            errorMessage = message
        }
    }

    // MARK: - 右键菜单

    private func contextMenu(for entry: ArtifactEntry<ConversationModels>) -> MenuModel {
        ArtifactCardMenu.model(
            for: entry,
            onOpen: { open(entry) },
            onOpenWebVersion: { version in
                MacArtifactOpener.openWeb(entry, version: version) { message in
                    errorMessage = message
                }
            },
            onDelete: { pendingDelete = entry }
        )
    }
}
