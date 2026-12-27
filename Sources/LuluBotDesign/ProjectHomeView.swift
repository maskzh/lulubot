import LuluBotClient
import LuluBotCore
import SwiftUI

/// 项目主页（Mac 与 iOS 共用）：平铺本项目全部未关闭话题，底部可展开「已关闭」按需分页加载
public struct ProjectHomeView: View {
    let session: EngineSession
    let projectId: String
    let onOpenThread: (BotThread) -> Void

    @State private var closedExpanded = false
    @State private var pendingRenameThread: BotThread?
    @State private var renameTitle = ""

    public init(session: EngineSession, projectId: String, onOpenThread: @escaping (BotThread) -> Void) {
        self.session = session
        self.projectId = projectId
        self.onOpenThread = onOpenThread
    }

    private var mirror: EngineMirror { session.mirror }

    public var body: some View {
        Group {
            if let project = mirror.project(id: projectId) {
                listContent(project)
            } else {
                ContentUnavailableView(L("项目已不存在", "Project Not Found"), systemImage: "folder.badge.questionmark")
            }
        }
        .onAppear {
            // 回到项目主页时清理尚未发送的本地草稿话题，不留空话题
            session.discardDraftThreads(projectId: projectId)
        }
        .alert(
            L("重命名话题", "Rename Topic"),
            isPresented: Binding(
                get: { pendingRenameThread != nil },
                set: { if !$0 { pendingRenameThread = nil } }
            ),
            presenting: pendingRenameThread
        ) { thread in
            TextField(L("话题名称", "Topic Name"), text: $renameTitle)
            Button(L("取消", "Cancel"), role: .cancel) { pendingRenameThread = nil }
            Button(L("确定", "OK")) {
                let trimmed = renameTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { session.perform(.renameThread(threadId: thread.id, title: trimmed)) }
                pendingRenameThread = nil
            }
        }
    }

    private func listContent(_ project: Project) -> some View {
        let isActive = project.status == .active
        let rows = mirror.projectHomeRows(projectId: projectId)
        return List {
            Section {
                if rows.isEmpty {
                    emptyState
                } else {
                    ForEach(rows) { row in
                        openRow(row, isActive: isActive)
                    }
                }
            }
            closedSection(project: project, isActive: isActive)
        }
        .listStyle(sidebarIndependentListStyle)
        .scrollContentBackground(.hidden)
        .background(pageBackground)
        .safeAreaInset(edge: .top) {
            if project.status != .active {
                ProjectReadOnlyNotice(project: project)
                    .padding(.top, DS.Spacing.sm)
            }
        }
        .onChange(of: closedExpanded) { _, expanded in
            guard expanded else { return }
            Task { @MainActor in
                await session.loadClosedThreads(projectId: projectId, reset: true)
            }
        }
    }

    /// 空项目占位（原生 ContentUnavailableView）
    private var emptyState: some View {
        ContentUnavailableView(
            L("还没有话题", "No Topics Yet"),
            systemImage: "bubble.left.and.bubble.right",
            description: Text(L("点右上角 + 开始", "Tap + at the top to start"))
        )
        .frame(maxWidth: .infinity)
        .padding(.vertical, DS.Spacing.section)
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    @ViewBuilder
    private func openRow(_ row: ProjectHomeRow, isActive: Bool) -> some View {
        let canClose = isActive && !row.thread.isDefault
        Button {
            onOpenThread(row.thread)
        } label: {
            ProjectThreadRow(row: row)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .tint(.primary)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if canClose {
                Button(role: .destructive) {
                    Task { @MainActor in _ = await session.closeThread(threadId: row.thread.id) }
                } label: {
                    Label(L("关闭", "Close"), systemImage: "xmark.circle")
                }
            }
        }
        .swipeActions(edge: .leading, allowsFullSwipe: false) {
            if isActive {
                Button {
                    beginRename(row.thread)
                } label: {
                    Label(L("重命名", "Rename"), systemImage: "pencil")
                }
                .tint(.gray)
            }
        }
        .nativeContextActions { rowMenu(row, isActive: isActive) }
    }

    @ViewBuilder
    private func closedSection(project: Project, isActive: Bool) -> some View {
        let closedRows = mirror.closedProjectRows(projectId: projectId)
        let isLoading = session.loadingClosedThreads.contains(projectId)
        let hasMore = mirror.closedNextCursor(projectId: projectId) != nil
        Section {
            DisclosureGroup(isExpanded: $closedExpanded) {
                ForEach(closedRows) { row in
                    closedRow(row, isActive: isActive)
                }
                if isLoading {
                    HStack(spacing: DS.Spacing.sm) {
                        ProgressView().controlSize(.small)
                        Text(L("加载中", "Loading")).foregroundStyle(.secondary)
                    }
                } else if closedRows.isEmpty && mirror.hasLoadedClosedThreads(projectId: projectId) {
                    Text(L("没有已关闭的话题", "No closed topics"))
                        .foregroundStyle(.secondary)
                }
                if hasMore && !isLoading {
                    Button {
                        Task { @MainActor in
                            await session.loadClosedThreads(projectId: projectId, reset: false)
                        }
                    } label: {
                        Text(L("加载更多", "Load More"))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }
            } label: {
                Text(L("已关闭", "Closed"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func closedRow(_ row: ProjectHomeRow, isActive: Bool) -> some View {
        Button {
            onOpenThread(row.thread)
        } label: {
            ProjectThreadRow(row: row)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .tint(.primary)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if isActive && !row.thread.isDefault && !row.thread.isSystemBackground {
                Button {
                    Task { @MainActor in _ = await session.reopenThread(threadId: row.thread.id) }
                } label: {
                    Label(L("重新打开", "Reopen"), systemImage: "arrow.uturn.backward")
                }
                .tint(.gray)
            }
        }
        .nativeContextActions { rowMenu(row, isActive: isActive) }
    }

    private func beginRename(_ thread: BotThread) {
        renameTitle = thread.title
        pendingRenameThread = thread
    }

    /// 行原生右键 / 长按菜单（左滑关闭、右滑重命名之外的原生入口）
    private func rowMenu(_ row: ProjectHomeRow, isActive: Bool) -> MenuModel {
        var elements: [MenuElement] = []
        if row.isClosed {
            if isActive && !row.thread.isDefault && !row.thread.isSystemBackground {
                elements.append(.action(title: L("重新打开", "Reopen"), icon: .systemImage("arrow.uturn.backward")) {
                    Task { @MainActor in _ = await session.reopenThread(threadId: row.thread.id) }
                })
            }
        } else if isActive {
            elements.append(.action(title: L("重命名", "Rename"), icon: .systemImage("pencil")) {
                beginRename(row.thread)
            })
            if !row.thread.isDefault {
                elements.append(.action(title: L("关闭", "Close"), icon: .systemImage("xmark.circle"), role: .destructive) {
                    Task { @MainActor in _ = await session.closeThread(threadId: row.thread.id) }
                })
            }
        }
        return MenuModel(elements: elements)
    }

    private var sidebarIndependentListStyle: some ListStyle {
        #if os(iOS)
        .insetGrouped
        #else
        .inset
        #endif
    }

    private var pageBackground: Color {
        #if os(iOS)
        Color(uiColor: .systemGroupedBackground)
        #else
        Color(nsColor: .windowBackgroundColor)
        #endif
    }
}
