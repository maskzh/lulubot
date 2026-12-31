import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 侧栏行高缓存：每种行种类首次使用时离屏实测一次并缓存，滚动过程不动态测量
@MainActor
enum SidebarRowHeights {
    /// 行高测量宽度：按侧栏默认宽度扣除列表水平外边距
    private static let rowWidth: CGFloat = WindowLayout.sidebarWidth - SidebarMetrics.listHorizontalPadding * 2

    /// 行高种类（同一种类共享固定高度）
    private enum Kind: Hashable {
        case conversation
        case projectParent
        case projectThread
        case projectEmpty
        case archivedHeader
        case searchSectionHeader
        case searchProjectRow
        case searchArtifact
        case searchMessageGroup
        case searchMessageHit
        case searchLoading
    }

    /// 按行种类缓存的实测高度
    private static var cachedHeights: [Kind: CGFloat] = [:]

    /// 返回某行的固定高度
    static func height(for row: SidebarRow) -> CGFloat {
        height(for: kind(for: row))
    }

    /// 行到行高种类的映射
    private static func kind(for row: SidebarRow) -> Kind {
        switch row {
        case .conversation:
            return .conversation
        case .project, .archivedProject:
            return .projectParent
        case .projectThread:
            return .projectThread
        case .projectEmpty:
            return .projectEmpty
        case .archivedHeader:
            return .archivedHeader
        case .searchProjectsHeader, .searchArtifactsHeader:
            return .searchSectionHeader
        case .searchProject:
            return .searchProjectRow
        case .searchArtifact:
            return .searchArtifact
        case .searchMessageGroup:
            return .searchMessageGroup
        case .searchMessageHit:
            return .searchMessageHit
        case .searchLoading:
            return .searchLoading
        }
    }

    /// 取缓存或首次实测
    private static func height(for kind: Kind) -> CGFloat {
        if let cached = cachedHeights[kind] { return cached }
        let measured = max(1, measure(sampleView(for: kind)))
        cachedHeights[kind] = measured
        return measured
    }

    /// 离屏测量视图固有高度
    private static func measure<V: View>(_ view: V) -> CGFloat {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: view.frame(width: rowWidth))
        host.layoutSubtreeIfNeeded()
        return ceil(host.fittingSize.height)
    }

    /// 各行的代表性样本视图（内容高度受行高限制稳定，与真实单元格使用同一视图类型）
    private static func sampleView(for kind: Kind) -> AnyView {
        switch kind {
        case .conversation:
            let bot = sampleBot()
            let data = ConversationListItemData(
                bot: bot,
                subtitle: "这是一段用于测高的双行中文摘要内容，覆盖混排最大行高与截断场景",
                lastActivity: Date(timeIntervalSince1970: 1_800_000_000),
                isPinned: true,
                unreadCount: 99,
                badgeState: .idle,
                agent: ExternalAgent(id: "codex", name: "Codex", command: ["codex"], integration: .codex),
                modelSummary: BotModelSummary(displayName: "Flash", rawModelId: "deepseek-chat", effort: .medium),
                enabledScheduleCount: 2,
                scheduleAlertLevel: nil
            )
            return AnyView(SidebarConversationRow(
                data: data,
                ref: ConversationRef(serverId: "local", conversationId: bot.id),
                isSelected: false,
                showsServerName: false,
                serverName: "",
                help: bot.name,
                onSelect: {},
                onOpenWindow: {}
            ))
        case .projectParent:
            return AnyView(SidebarProjectParentRow(
                data: sampleProjectData(),
                isSelected: false,
                isExpanded: true,
                isProjectActive: true,
                helpText: "示例项目",
                newThreadMenuAnchor: NativeMenuAnchorBox(),
                onToggleExpand: {},
                onNewThread: {},
                onShowInfo: {}
            ))
        case .projectThread:
            return AnyView(ProjectWindowThreadRow(
                row: sampleProjectHomeRow(),
                isSelected: false,
                isProjectActive: true,
                onSelect: {}
            ))
        case .projectEmpty:
            return AnyView(SidebarProjectEmptyRow())
        case .archivedHeader:
            return AnyView(SidebarArchivedHeaderRow(count: 1, isExpanded: false, onToggle: {}))
        case .searchSectionHeader:
            return AnyView(SidebarSearchSectionHeader(title: L("项目", "Projects")))
        case .searchProjectRow:
            return AnyView(SidebarProjectRow(
                data: sampleProjectData(),
                isSelected: false,
                showsServerName: false,
                serverName: "",
                onSelect: {}
            ))
        case .searchArtifact:
            return AnyView(
                ArtifactSearchRow(
                    kind: ArtifactKind.web,
                    title: "示例制品",
                    subtitle: "网页 · 示例 Bot"
                )
                .padding(.horizontal, SidebarMetrics.rowHorizontalPadding)
                .padding(.vertical, SidebarMetrics.rowVerticalPadding)
            )
        case .searchMessageGroup:
            let group = MessageSearchGroup(
                ref: ConversationRef(serverId: "local", conversationId: "sample-bot"),
                name: "示例会话",
                avatar: .none,
                remoteFiles: RemoteFiles(),
                totalHits: 0,
                hits: []
            )
            return AnyView(
                SearchResultGroupHeader(group: group)
                    .padding(.horizontal, SidebarMetrics.rowHorizontalPadding)
                    .padding(.top, SidebarMetrics.searchGroupGap)
            )
        case .searchMessageHit:
            let hit = SearchMessageHit(
                taskId: "sample-task",
                role: "bot",
                kind: "reply",
                text: String(repeating: "这是一段用于测高的命中消息摘要内容，", count: 8),
                createdAt: Date(timeIntervalSince1970: 1_800_000_000)
            )
            return AnyView(
                MessageSearchHitRow(hit: hit, conversationName: "示例会话", query: "关键词", isClosed: false)
                    .padding(.horizontal, SidebarMetrics.rowHorizontalPadding)
                    .padding(.vertical, DS.Spacing.xxs)
            )
        case .searchLoading:
            return AnyView(SidebarSearchLoadingCell())
        }
    }

    /// 对话行样本 Bot（覆盖 Lulu 头像与全装饰标题行）
    private static func sampleBot() -> Bot {
        Bot(id: "sample-bot", name: "示例 Bot", agentId: "codex", workspacePath: "/tmp/sample-bot", avatar: Bot.luluAvatar)
    }

    /// 项目行样本数据（含未读角标，确保固定行高覆盖最满形态）
    private static func sampleProjectData() -> ProjectListItemData {
        let project = Project(id: "sample-project", name: "示例项目", leadBotId: "sample-bot")
        let overview = ProjectOverview(
            project: project,
            leadName: "示例 Bot",
            memberCount: 3,
            isBusy: true,
            unreadCount: 99
        )
        return ProjectListItemData(
            project: project,
            overview: overview,
            latestActivity: Date(timeIntervalSince1970: 1_800_000_000)
        )
    }

    /// 项目会话子行样本数据（含跨 Bot 派单前缀、双行中文摘要与未读角标）
    private static func sampleProjectHomeRow() -> ProjectHomeRow {
        let bot = sampleBot()
        let thread = BotThread(
            id: "sample-thread",
            botId: bot.id,
            projectId: "sample-project",
            title: "示例会话",
            kind: .user
        )
        return ProjectHomeRow(
            thread: thread,
            bot: bot,
            dispatcher: nil,
            statusLevel: .waitingConfirmation,
            statusText: "等你确认",
            prefixText: "Lumi",
            summary: "这是一段用于测高的双行中文会话摘要内容，确保未读角标与双行预览不会超出固定行高",
            unreadCount: 99,
            isClosed: false,
            lastActiveAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
    }
}
