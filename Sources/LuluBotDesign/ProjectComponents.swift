import LuluBotClient
import LuluBotCore
import SwiftUI

/// 项目圆角方形图标（与长期 Bot 圆形头像区分；默认品牌浅底 + 文件夹符号）
public struct ProjectIcon: View {
    let project: Project
    let size: CGFloat
    /// 是否有进行中 / 待处理的工作（右下角极简状态点）
    let isBusy: Bool
    /// 圆角半径（列表默认 md，侧栏大图标传 lg）
    let cornerRadius: CGFloat

    /// 图标符号边长占图标框的比例
    private static let symbolRatio: CGFloat = 0.46

    public init(project: Project, size: CGFloat, isBusy: Bool = false, cornerRadius: CGFloat = DS.Radius.md) {
        self.project = project
        self.size = size
        self.isBusy = isBusy
        self.cornerRadius = cornerRadius
    }

    public var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(BrandTheme.subtleTintFill)
            .frame(width: size, height: size)
            .overlay {
                Image(systemName: "folder.fill")
                    .font(.system(size: size * Self.symbolRatio, weight: .semibold))
                    .foregroundStyle(BrandTheme.accent)
            }
            .overlay(alignment: .bottomTrailing) {
                if isBusy {
                    Circle()
                        .fill(BrandTheme.accent)
                        .frame(width: DS.Bubble.typingDotSize, height: DS.Bubble.typingDotSize)
                        .padding(DS.Spacing.xxs)
                }
            }
            .accessibilityHidden(true)
    }
}

/// 项目成员身份标签（Lead / 项目角色 / 受邀成员）
public struct ProjectRoleBadge: View {
    let role: ProjectMemberKind

    public init(role: ProjectMemberKind) {
        self.role = role
    }

    public var body: some View {
        Text(ProjectRoleBadge.title(for: role))
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, DS.Spacing.sm)
            .padding(.vertical, DS.Spacing.xxs)
            .background(fill, in: Capsule())
            .fixedSize()
    }

    private var fill: AnyShapeStyle {
        role == .lead ? BrandTheme.subtleTintFill : AnyShapeStyle(.fill.tertiary)
    }

    /// 成员身份展示文案
    public static func title(for role: ProjectMemberKind) -> String {
        switch role {
        case .lead: return "Lead"
        case .projectRole: return L("项目角色", "Project Role")
        case .invited: return L("受邀成员", "Invited")
        }
    }
}

/// 看板卡片状态展示样式（色点与文案）
public enum ProjectCardStatusDisplay {
    /// 状态圆点颜色
    public static func color(for status: BoardCardStatus) -> Color {
        switch status {
        case .blocked: return .orange
        case .doing: return BrandTheme.accent
        case .todo: return .secondary
        case .done: return .green
        }
    }

    /// 状态文案
    public static func title(for status: BoardCardStatus) -> String {
        switch status {
        case .blocked: return L("受阻", "Blocked")
        case .doing: return L("进行中", "Doing")
        case .todo: return L("待办", "Todo")
        case .done: return L("已完成", "Done")
        }
    }
}

/// 看板卡片状态圆点
public struct ProjectCardStatusDot: View {
    let status: BoardCardStatus

    public init(status: BoardCardStatus) {
        self.status = status
    }

    public var body: some View {
        Circle()
            .fill(ProjectCardStatusDisplay.color(for: status))
            .frame(width: DS.Bubble.typingDotSize, height: DS.Bubble.typingDotSize)
            .accessibilityHidden(true)
    }
}

/// 顶栏轻量进展胶囊内容：有受阻 / 进行中时显示极简状态点计数，无卡片时弱化展示
public struct ProjectProgressBadge: View {
    let counts: ProjectProgressCounts

    public init(counts: ProjectProgressCounts) {
        self.counts = counts
    }

    public var body: some View {
        HStack(spacing: DS.Spacing.xs) {
            Image(systemName: "chart.bar.doc.horizontal")
                .font(.caption.weight(.semibold))
            Text(L("进展", "Progress"))
                .font(.caption.weight(.semibold))
            if counts.blocked > 0 {
                countDot(color: ProjectCardStatusDisplay.color(for: .blocked), count: counts.blocked)
            }
            if counts.doing > 0 {
                countDot(color: ProjectCardStatusDisplay.color(for: .doing), count: counts.doing)
            }
        }
        .foregroundStyle(counts.total == 0 ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
        .fixedSize()
    }

    private func countDot(color: Color, count: Int) -> some View {
        HStack(spacing: DS.Spacing.xxs) {
            Circle()
                .fill(color)
                .frame(width: DS.Bubble.typingDotSize, height: DS.Bubble.typingDotSize)
            Text("\(count)")
                .font(.caption2.weight(.semibold).monospacedDigit())
                .foregroundStyle(.primary)
        }
    }
}

/// 顶栏项目名 + 「成员 · 话题 ▾」胶囊内容（已归档项目显示只读提示）
public struct ProjectHeaderCapsule: View {
    let project: Project
    let bot: Bot
    let thread: BotThread
    let isReadOnly: Bool
    /// 是否显示「成员 · 话题 ▾」入口提示（iOS 标题栏空间紧凑时只靠点击标题拉起）
    let showsMembersAffordance: Bool

    public init(project: Project, bot: Bot, thread: BotThread, isReadOnly: Bool, showsMembersAffordance: Bool = true) {
        self.project = project
        self.bot = bot
        self.thread = thread
        self.isReadOnly = isReadOnly
        self.showsMembersAffordance = showsMembersAffordance
    }

    public var body: some View {
        HStack(spacing: DS.Spacing.md) {
            ProjectIcon(project: project, size: DS.Avatar.md)
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: DS.Spacing.xs) {
                    Text(project.name)
                        .font(.body.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: DS.Control.sessionHeaderTitleMaxWidth, alignment: .leading)
                    if isReadOnly {
                        Image(systemName: "lock.fill")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                }
                if isReadOnly {
                    Text(L("已归档 · 只读", "Archived · Read-only"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Text("\(bot.name) · \(thread.title)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: DS.Control.sessionHeaderTitleMaxWidth, alignment: .leading)
                }
            }
            if showsMembersAffordance {
                HStack(spacing: DS.Spacing.xxs) {
                    Text(L("成员 · 话题", "Members · Topics"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .fixedSize()
            }
        }
        .help(helpText)
        .accessibilityLabel(helpText)
    }

    private var helpText: String {
        if isReadOnly {
            return L("\(project.name) · 已归档只读", "\(project.name) · Archived read-only")
        }
        return "\(project.name) · \(bot.name) · \(thread.title) · \(L("成员与话题", "Members & Topics"))"
    }
}

/// 已归档项目顶部只读提示胶囊
public struct ProjectReadOnlyNotice: View {
    let project: Project

    public init(project: Project) {
        self.project = project
    }

    public var body: some View {
        HStack(spacing: DS.Spacing.sm) {
            Image(systemName: "lock.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(L("「\(project.name)」已归档，仅可查看历史记录", "\"\(project.name)\" is archived and read-only"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, DS.Spacing.xl)
        .padding(.vertical, DS.Spacing.sm)
        .glassEffect(.regular, in: .capsule)
        .accessibilityLabel(L("项目已归档，只读", "Project archived, read-only"))
    }
}

/// 项目列表行（iOS 首页项目列表与双端已归档项目列表共用，对齐「信息」列表节奏）
public struct ProjectListRow: View {
    let project: Project
    let subtitle: String
    let date: Date?
    let unreadCount: Int
    let isBusy: Bool
    let isArchived: Bool

    /// 列表头像直径（对齐 iOS 首页会话列表行）
    private static var iconSize: CGFloat { DS.Avatar.xl }
    /// 图标与正文间距
    private static let iconTextSpacing: CGFloat = DS.Spacing.xl
    /// 标题与摘要间距
    private static let titleSubtitleSpacing: CGFloat = DS.Spacing.xs
    /// 摘要两行行距
    private static let subtitleLineSpacing: CGFloat = DS.Spacing.xxs
    /// 摘要预览固定行数
    private static let previewLineLimit = 2

    public init(
        project: Project,
        subtitle: String,
        date: Date? = nil,
        unreadCount: Int = 0,
        isBusy: Bool = false,
        isArchived: Bool = false
    ) {
        self.project = project
        self.subtitle = subtitle
        self.date = date
        self.unreadCount = unreadCount
        self.isBusy = isBusy
        self.isArchived = isArchived
    }

    public var body: some View {
        HStack(alignment: .center, spacing: Self.iconTextSpacing) {
            ProjectIcon(project: project, size: Self.iconSize, isBusy: isBusy)
            VStack(alignment: .leading, spacing: Self.titleSubtitleSpacing) {
                HStack(alignment: .center, spacing: DS.Spacing.md) {
                    Text(project.name)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .layoutPriority(1)
                    if isArchived {
                        Text(L("已归档", "Archived"))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, DS.Spacing.sm)
                            .padding(.vertical, DS.Spacing.xxs)
                            .background(.fill.tertiary, in: Capsule())
                            .fixedSize()
                    }
                    Spacer(minLength: DS.Spacing.xs)
                    if let date {
                        Text(ChatTimeFormat.listStamp(date))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize()
                    }
                }
                HStack(alignment: .center, spacing: DS.Spacing.md) {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineSpacing(Self.subtitleLineSpacing)
                        .lineLimit(Self.previewLineLimit, reservesSpace: true)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if unreadCount > 0 {
                        UnreadCountBadge(count: unreadCount)
                    }
                }
            }
        }
    }
}

/// 归档确认弹窗文案（Mac 与 iOS 共用，确认样式由各端原生弹窗承载）
public enum ProjectArchivePrompt {
    /// 弹窗标题
    public static func title(for project: Project) -> String {
        L("归档「\(project.name)」？", "Archive \"\(project.name)\"?")
    }

    /// 预检与确认弹窗正文：列出阻塞项并说明归档边界
    public static func message(for precheck: ProjectArchivePrecheck) -> String {
        let note = L(
            "归档会停止项目内的话题并冻结看板，对话与历史记录会保留。",
            "Archiving stops the project's topics and freezes its board. Conversations and history are kept."
        )
        guard !precheck.blockers.isEmpty else { return note }
        let header = L("以下事项仍在进行：", "Still in progress:")
        return "\(header)\n" + precheck.blockers.joined(separator: "\n") + "\n" + note
    }

    /// 确认按钮文案
    public static let confirmTitle = L("归档", "Archive")
}

/// 已归档项目条目（跨服已归档列表展示用）
public struct ArchivedProjectEntry: Identifiable, Equatable, Sendable {
    public let project: Project
    public let serverId: String
    public let serverName: String?
    public let leadName: String?

    public var id: String { "\(serverId)|\(project.id)" }

    public init(project: Project, serverId: String, serverName: String?, leadName: String?) {
        self.project = project
        self.serverId = serverId
        self.serverName = serverName
        self.leadName = leadName
    }
}

/// 项目摘要副标题文案（成员数与进展计数）
public enum ProjectSubtitle {
    /// 活跃项目列表用：Lead + 成员数 + 进展摘要
    public static func forOverview(_ overview: ProjectOverview) -> String {
        var parts: [String] = []
        if let lead = overview.leadName {
            parts.append(L("Lead：\(lead)", "Lead: \(lead)"))
        }
        parts.append(L("\(overview.memberCount) 位成员", "\(overview.memberCount) members"))
        let activeCount = overview.progress.blocked + overview.progress.doing
        if activeCount > 0 {
            parts.append(L("\(activeCount) 项进行中", "\(activeCount) active"))
        }
        return parts.joined(separator: " · ")
    }

    /// 已归档项目列表用
    public static func forArchived(_ entry: ArchivedProjectEntry) -> String {
        var parts: [String] = [L("已归档", "Archived")]
        if let lead = entry.leadName {
            parts.append(L("Lead：\(lead)", "Lead: \(lead)"))
        }
        if let serverName = entry.serverName, !serverName.isEmpty {
            parts.append(serverName)
        }
        return parts.joined(separator: " · ")
    }
}
