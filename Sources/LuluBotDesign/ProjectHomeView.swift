import LuluBotClient
import LuluBotCore
import SwiftUI

/// 项目主页（Mac 与 iOS 共用）：平铺本项目全部未关闭话题
public struct ProjectHomeView: View {
    let session: EngineSession
    let projectId: String
    let onOpenThread: (BotThread) -> Void
    let terminalEntry: SessionTerminalEntry?
    let onOpenTerminal: ((BotThread, Bot) -> Void)?
    let models: ConversationModels?

    @State private var pendingRenameThread: BotThread?
    @State private var renameTitle = ""

    /// iOS 通栏列表行内边距（对齐首页会话列表的舒展节奏）
    private static let iosRowInsets = EdgeInsets(
        top: DS.Spacing.xl,
        leading: DS.Spacing.xxl,
        bottom: DS.Spacing.xl,
        trailing: DS.Spacing.xxl
    )

    public init(
        session: EngineSession,
        projectId: String,
        onOpenThread: @escaping (BotThread) -> Void,
        terminalEntry: SessionTerminalEntry? = nil,
        onOpenTerminal: ((BotThread, Bot) -> Void)? = nil,
        models: ConversationModels? = nil
    ) {
        self.session = session
        self.projectId = projectId
        self.onOpenThread = onOpenThread
        self.terminalEntry = terminalEntry
        self.onOpenTerminal = onOpenTerminal
        self.models = models
    }

    private var mirror: EngineMirror { session.mirror }

    public var body: some View {
        let rows = mirror.projectHomeRows(projectId: projectId)
        let openThreadIds = rows.map(\.id)
        Group {
            if let project = mirror.project(id: projectId) {
                listContent(project, rows: rows)
            } else {
                ContentUnavailableView(L("项目已不存在", "Project Not Found"), systemImage: "folder.badge.questionmark")
            }
        }
        .onAppear {
            models?.prewarmProject(projectId)
        }
        .onChange(of: openThreadIds) { _, _ in
            models?.prewarmProject(projectId)
        }
        .alert(
            L("重命名会话", "Rename Session"),
            isPresented: Binding(
                get: { pendingRenameThread != nil },
                set: { if !$0 { pendingRenameThread = nil } }
            ),
            presenting: pendingRenameThread
        ) { thread in
            TextField(L("会话名称", "Session Name"), text: $renameTitle)
            Button(L("取消", "Cancel"), role: .cancel) { pendingRenameThread = nil }
            Button(L("确定", "OK")) {
                let trimmed = renameTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { session.perform(.renameThread(threadId: thread.id, title: trimmed)) }
                pendingRenameThread = nil
            }
        }
    }

    private func listContent(_ project: Project, rows: [ProjectHomeRow]) -> some View {
        let isActive = project.status == .active
        return List {
            Section {
                if rows.isEmpty {
                    // 非活跃项目没有「+」入口，显示只读空状态
                    if isActive {
                        emptyState
                    } else {
                        noOpenThreadsState
                    }
                } else {
                    ForEach(rows) { row in
                        openRow(row, isActive: isActive, isFirst: row.id == rows.first?.id)
                    }
                }
            }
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
            L("还没有会话", "No Sessions Yet"),
            systemImage: "bubble.left.and.bubble.right",
            description: Text(L("点右上角 + 开始", "Tap + at the top to start"))
        )
        .frame(maxWidth: .infinity)
        .padding(.vertical, DS.Spacing.section)
        .listRowBackground(DS.Surface.pageBackground)
        .listRowSeparator(.hidden)
    }

    /// 非活跃项目（归档中 / 已归档）无开放话题占位（原生 ContentUnavailableView）
    private var noOpenThreadsState: some View {
        ContentUnavailableView(
            L("暂无开放会话", "No Open Sessions"),
            systemImage: "bubble.left.and.bubble.right"
        )
        .frame(maxWidth: .infinity)
        .padding(.vertical, DS.Spacing.section)
        .listRowBackground(DS.Surface.pageBackground)
        .listRowSeparator(.hidden)
    }

    private func openRow(_ row: ProjectHomeRow, isActive: Bool, isFirst: Bool) -> some View {
        let canComplete = isActive && !row.thread.isDefault && !row.thread.isDraft && !row.isClosed
        let canRename = isActive && session.mirror.canRenameThread(row.thread)
        return projectRowChrome(
            Button {
                onOpenThread(row.thread)
            } label: {
                ProjectThreadRow(row: row)
                    .equatable()
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .tint(.primary)
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                if canComplete {
                    Button(L("完成", "Complete")) {
                        Task { @MainActor in _ = await session.closeThread(threadId: row.thread.id) }
                    }
                    .tint(DS.SwipeAction.neutral)
                }
            }
            .swipeActions(edge: .leading, allowsFullSwipe: false) {
                if canRename {
                    Button(L("重命名", "Rename")) {
                        beginRename(row.thread)
                    }
                    .tint(DS.SwipeAction.neutral)
                }
            }
            .nativeContextActions { rowMenu(row, isActive: isActive) },
            isFirst: isFirst
        )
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

    /// 行原生右键 / 长按菜单（左滑完成、右滑重命名之外的原生入口；按编辑 / 打开方式 / 收尾分段与 Mac 对齐）
    private func rowMenu(_ row: ProjectHomeRow, isActive: Bool) -> MenuModel {
        var editSection: [MenuElement] = []
        if isActive, session.mirror.canRenameThread(row.thread) {
            editSection.append(.action(title: L("重命名", "Rename"), icon: .systemImage("pencil")) {
                beginRename(row.thread)
            })
        }
        var openSection: [MenuElement] = []
        if let terminalEntry, let onOpenTerminal, let bot = row.bot {
            openSection.append(.action(title: terminalEntry.openTitle, icon: .systemImage(SessionTerminalEntry.symbolName)) {
                onOpenTerminal(row.thread, bot)
            })
        }
        var finishSection: [MenuElement] = []
        if isActive, !row.thread.isDefault, !row.thread.isDraft, !row.isClosed {
            finishSection.append(.action(title: L("完成", "Complete"), icon: .systemImage("checkmark")) {
                Task { @MainActor in _ = await session.closeThread(threadId: row.thread.id) }
            })
        }
        return MenuModel.sectioned([editSection, openSection, finishSection])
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
