import LuluBotClient
import LuluBotCore
import SwiftUI

/// 项目主页（Mac 与 iOS 共用）：平铺本项目全部未关闭话题，底部折叠「已完成」分页分组
public struct ProjectHomeView: View {
    let session: EngineSession
    let projectId: String
    let onOpenThread: (BotThread) -> Void

    @State private var pendingRenameThread: BotThread?
    @State private var renameTitle = ""
    /// 「已完成」分组是否展开（展开时按游标分页拉取已关闭话题）
    @State private var completedExpanded = false

    /// iOS 通栏列表行内边距（对齐首页会话列表的舒展节奏）
    private static let iosRowInsets = EdgeInsets(
        top: DS.Spacing.xl,
        leading: DS.Spacing.xxl,
        bottom: DS.Spacing.xl,
        trailing: DS.Spacing.xxl
    )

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
        .task(id: projectId) {
            // 切换项目先折叠；非活跃项目（已归档 / 归档中）无开放话题时自动展开并加载已完成话题
            completedExpanded = false
            guard let project = mirror.project(id: projectId) else { return }
            if project.status != .active && mirror.projectHomeRows(projectId: projectId).isEmpty {
                completedExpanded = true
                await session.loadClosedThreads(projectId: projectId, reset: true)
            }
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
                    // 非活跃项目没有「+」入口，不再显示新建引导
                    if isActive {
                        emptyState
                    }
                } else {
                    ForEach(rows) { row in
                        openRow(row, isActive: isActive, isFirst: row.id == rows.first?.id)
                    }
                }
            }
            completedSection(isActive: isActive)
        }
        .listStyle(sidebarIndependentListStyle)
        #if os(iOS)
        .scrollEdgeEffectStyle(.soft, for: .top)
        #endif
        .scrollContentBackground(.hidden)
        .background(pageBackground)
        .safeAreaInset(edge: .top) {
            if project.status != .active {
                ProjectReadOnlyNotice(project: project)
                    .padding(.top, DS.Spacing.sm)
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
        .listRowBackground(DS.Surface.pageBackground)
        .listRowSeparator(.hidden)
    }

    private func openRow(_ row: ProjectHomeRow, isActive: Bool, isFirst: Bool) -> some View {
        let canComplete = isActive && !row.thread.isDefault
        return projectRowChrome(
            Button {
                onOpenThread(row.thread)
            } label: {
                ProjectThreadRow(row: row)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .tint(.primary)
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                if canComplete {
                    Button {
                        Task { @MainActor in _ = await session.closeThread(threadId: row.thread.id) }
                    } label: {
                        Label(L("完成", "Complete"), systemImage: "checkmark.circle")
                    }
                    .tint(.gray)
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
            .nativeContextActions { rowMenu(row, isActive: isActive) },
            isFirst: isFirst
        )
    }

    /// 「已完成」分组：折叠头行与展开后的已完成行同处一个 Section 顶层，避免 DisclosureGroup 在 iOS plain 列表下缩进错位
    @ViewBuilder
    private func completedSection(isActive: Bool) -> some View {
        let closedRows = mirror.closedProjectRows(projectId: projectId)
        let isLoading = session.loadingClosedThreads.contains(projectId)
        let hasMore = mirror.closedNextCursor(projectId: projectId) != nil
        Section {
            auxiliaryRowChrome(completedHeaderRow(isLoading: isLoading))
            if completedExpanded {
                ForEach(closedRows) { row in
                    closedRow(row, isActive: isActive)
                }
                if isLoading {
                    auxiliaryRowChrome(loadingRow)
                } else if closedRows.isEmpty && mirror.hasLoadedClosedThreads(projectId: projectId) {
                    auxiliaryRowChrome(emptyCompletedRow)
                }
                if hasMore && !isLoading {
                    auxiliaryRowChrome(loadMoreRow)
                }
            }
        }
    }

    /// 「已完成」折叠头行：点击切换展开 / 收起，加载中在右侧伴随小号进度指示
    private func completedHeaderRow(isLoading: Bool) -> some View {
        Button {
            completedExpanded.toggle()
            if completedExpanded {
                Task { @MainActor in
                    await session.loadClosedThreads(projectId: projectId, reset: true)
                }
            }
        } label: {
            HStack(spacing: DS.Spacing.sm) {
                Text(L("已完成", "Completed"))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer(minLength: DS.Spacing.sm)
                if isLoading {
                    ProgressView().controlSize(.small)
                }
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(completedExpanded ? 90 : 0))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .tint(.primary)
    }

    private var loadingRow: some View {
        HStack(spacing: DS.Spacing.sm) {
            ProgressView().controlSize(.small)
            Text(L("加载中", "Loading")).foregroundStyle(.secondary)
        }
    }

    private var emptyCompletedRow: some View {
        Text(L("没有已完成的话题", "No completed topics"))
            .foregroundStyle(.secondary)
    }

    private var loadMoreRow: some View {
        Button {
            Task { @MainActor in
                await session.loadClosedThreads(projectId: projectId, reset: false)
            }
        } label: {
            Text(L("加载更多", "Load More"))
                .foregroundStyle(Color.secondary)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// 已完成话题行：复用开放话题行外观，支持进入话题与重新打开
    private func closedRow(_ row: ProjectHomeRow, isActive: Bool) -> some View {
        let canReopen = isActive && !row.thread.isDefault && !row.thread.isSystemBackground
        return projectRowChrome(
            Button {
                onOpenThread(row.thread)
            } label: {
                ProjectThreadRow(row: row)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .tint(.primary)
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                if canReopen {
                    Button {
                        Task { @MainActor in _ = await session.reopenThread(threadId: row.thread.id) }
                    } label: {
                        Label(L("重新打开", "Reopen"), systemImage: "arrow.uturn.backward")
                    }
                    .tint(.gray)
                }
            }
            .nativeContextActions {
                var elements: [MenuElement] = []
                if canReopen {
                    elements.append(.action(title: L("重新打开", "Reopen"), icon: .systemImage("arrow.uturn.backward")) {
                        Task { @MainActor in _ = await session.reopenThread(threadId: row.thread.id) }
                    })
                }
                return MenuModel(elements: elements)
            },
            isFirst: false
        )
    }

    /// 折叠头行、空态、加载中与「加载更多」等辅助行外观：与话题行同底色，iOS 左缘对齐 iosRowInsets
    @ViewBuilder
    private func auxiliaryRowChrome<Content: View>(_ content: Content) -> some View {
        #if os(iOS)
        content
            .listRowInsets(Self.iosRowInsets)
            .listRowSeparator(.hidden)
            .listRowBackground(DS.Surface.pageBackground)
        #else
        content
            .listRowBackground(DS.Surface.pageBackground)
        #endif
    }

    /// iOS 通栏白底列表行外观（对齐首页会话列表）；Mac 维持系统 inset 列表默认行样式
    @ViewBuilder
    private func projectRowChrome<Content: View>(_ content: Content, isFirst: Bool) -> some View {
        #if os(iOS)
        content
            .listRowInsets(Self.iosRowInsets)
            .listRowSeparator(.hidden, edges: isFirst ? .top : [])
            .listRowBackground(DS.Surface.pageBackground)
        #else
        content
            .listRowBackground(DS.Surface.pageBackground)
        #endif
    }

    private func beginRename(_ thread: BotThread) {
        renameTitle = thread.title
        pendingRenameThread = thread
    }

    /// 行原生右键 / 长按菜单（左滑完成、右滑重命名之外的原生入口）
    private func rowMenu(_ row: ProjectHomeRow, isActive: Bool) -> MenuModel {
        var elements: [MenuElement] = []
        if isActive {
            elements.append(.action(title: L("重命名", "Rename"), icon: .systemImage("pencil")) {
                beginRename(row.thread)
            })
            if !row.thread.isDefault {
                elements.append(.action(title: L("完成", "Complete"), icon: .systemImage("checkmark.circle")) {
                    Task { @MainActor in _ = await session.closeThread(threadId: row.thread.id) }
                })
            }
        }
        return MenuModel(elements: elements)
    }

    private var sidebarIndependentListStyle: some ListStyle {
        #if os(iOS)
        .plain
        #else
        .inset
        #endif
    }

    private var pageBackground: Color { DS.Surface.pageBackground }
}
