import LuluBotClient
import LuluBotCore
import SwiftUI
/// 项目圆角方形图标（与长期 Bot 圆形头像区分；品牌浅底 + 文件夹符号，忙碌点复用头像徽标）
public struct ProjectIcon: View {
    let size: CGFloat
    let isBusy: Bool
    let cornerRadius: CGFloat
    /// 图标符号边长占图标框的比例
    private static let symbolRatio: CGFloat = 0.46
    public init(size: CGFloat, isBusy: Bool = false, cornerRadius: CGFloat = DS.Radius.md) {
        self.size = size; self.isBusy = isBusy; self.cornerRadius = cornerRadius
    }
    public var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(BrandTheme.subtleTintFill)
            .frame(width: size, height: size)
            .overlay {
                Image(systemName: "folder.fill").font(.system(size: size * Self.symbolRatio, weight: .semibold)).foregroundStyle(BrandTheme.accent)
            }
            .botStatusBadge(state: isBusy ? .working : .offline, avatarSize: size).accessibilityHidden(true)
    }
}
/// 项目成员身份标签（Lead / 项目角色 / 受邀成员）
public struct ProjectRoleBadge: View {
    let role: ProjectMemberKind
    public init(role: ProjectMemberKind) { self.role = role }
    public var body: some View {
        Text(Self.title(for: role)).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            .padding(.horizontal, DS.Spacing.sm).padding(.vertical, DS.Spacing.xxs)
            .background(role == .lead ? BrandTheme.subtleTintFill : AnyShapeStyle(.fill.tertiary), in: Capsule()).fixedSize()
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
/// 看板卡片状态圆点
public struct ProjectCardStatusDot: View {
    let status: BoardCardStatus
    public init(status: BoardCardStatus) { self.status = status }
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
    public static func title(for status: BoardCardStatus) -> String { status.title }
    public var body: some View {
        Circle().fill(Self.color(for: status)).frame(width: DS.Bubble.typingDotSize, height: DS.Bubble.typingDotSize).accessibilityHidden(true)
    }
}
/// 顶栏轻量进展胶囊内容：有受阻 / 进行中时显示极简状态点计数，无卡片时弱化展示
public struct ProjectProgressBadge: View {
    let counts: ProjectProgressCounts
    public init(counts: ProjectProgressCounts) { self.counts = counts }
    public var body: some View {
        HStack(spacing: DS.Spacing.xs) {
            Image(systemName: "chart.bar.doc.horizontal").font(.caption.weight(.semibold))
            Text(L("进展", "Progress")).font(.caption.weight(.semibold))
            if counts.blocked > 0 { countDot(.blocked, counts.blocked) }
            if counts.doing > 0 { countDot(.doing, counts.doing) }
        }
        .foregroundStyle(counts.total == 0 ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
        .fixedSize()
    }
    private func countDot(_ status: BoardCardStatus, _ count: Int) -> some View {
        HStack(spacing: DS.Spacing.xxs) {
            ProjectCardStatusDot(status: status)
            Text("\(count)").font(.caption2.weight(.semibold).monospacedDigit()).foregroundStyle(.primary)
        }
    }
}
/// 顶栏项目名 + 「成员 · 话题 ▾」胶囊内容
public struct ProjectHeaderCapsule: View {
    let project: Project
    let bot: Bot
    let thread: BotThread
    /// 是否显示「成员 · 话题 ▾」入口提示（iOS 标题栏空间紧凑时只靠点击标题拉起）
    let showsMembersAffordance: Bool
    /// 项目内开放话题总数
    let openTopicCount: Int
    /// 当前话题之外是否存在忙碌或有未读的开放话题
    let hasOtherTopicActivity: Bool
    public init(
        project: Project,
        bot: Bot,
        thread: BotThread,
        showsMembersAffordance: Bool = true,
        openTopicCount: Int = 0,
        hasOtherTopicActivity: Bool = false
    ) {
        self.project = project; self.bot = bot; self.thread = thread; self.showsMembersAffordance = showsMembersAffordance
        self.openTopicCount = openTopicCount; self.hasOtherTopicActivity = hasOtherTopicActivity
    }
    public var body: some View {
        HStack(spacing: DS.Spacing.md) {
            ProjectIcon(size: DS.Avatar.md)
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: DS.Spacing.sm) {
                    Text(project.name).font(.body.weight(.semibold)).lineLimit(1).truncationMode(.tail)
                        .frame(maxWidth: DS.Control.sessionHeaderTitleMaxWidth, alignment: .leading)
                        .fixedSize(horizontal: true, vertical: false)
                    BotTopicBadge(openCount: openTopicCount, hasOtherActivity: hasOtherTopicActivity)
                }
                Text("\(bot.name) · \(thread.title)").font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                    .frame(maxWidth: DS.Control.sessionHeaderTitleMaxWidth, alignment: .leading)
                    .fixedSize(horizontal: true, vertical: false)
            }
            if showsMembersAffordance {
                HStack(spacing: DS.Spacing.xxs) {
                    Text(L("成员 · 话题", "Members · Topics")).font(.caption.weight(.medium))
                    Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
                }
                .foregroundStyle(.secondary)
                .fixedSize()
            }
        }
        .help(helpText).accessibilityLabel(helpText)
    }
    private var helpText: String { "\(project.name) · \(bot.name) · \(thread.title) · \(L("成员与话题", "Members & Topics"))" }
}
/// 已归档项目顶部只读提示胶囊
public struct ProjectReadOnlyNotice: View {
    let project: Project
    public init(project: Project) { self.project = project }
    public var body: some View {
        HStack(spacing: DS.Spacing.sm) {
            Image(systemName: "lock.fill").font(.caption.weight(.semibold))
            Text(project.status == .archiving ? L("「\(project.name)」正在归档，仅可查看历史记录", "\"\(project.name)\" is archiving") : L("「\(project.name)」已归档，仅可查看历史记录", "\"\(project.name)\" is archived and read-only")).font(.caption).lineLimit(1)
        }
        .foregroundStyle(.secondary).padding(.horizontal, DS.Spacing.xl).padding(.vertical, DS.Spacing.sm)
        .glassEffect(.regular, in: .capsule).accessibilityLabel(L("项目已归档，只读", "Project archived, read-only"))
    }
}
/// 项目列表行（共享）：圆角方形图标、名称、副标题、时间、未读与归档标记
public struct ProjectListRow: View {
    let project: Project
    let subtitle: String
    /// 结构化第二行摘要；为空时副标题按固定两行占位展示
    let secondarySubtitle: String?
    let date: Date?
    let unreadCount: Int
    let isBusy: Bool
    let isArchived: Bool
    /// 列表头像直径（对齐 iOS 首页会话列表行）
    private static var iconSize: CGFloat { DS.Avatar.xl }
    /// 摘要预览固定行数
    private static let previewLineLimit = 2
    public init(
        project: Project,
        subtitle: String,
        secondarySubtitle: String? = nil,
        date: Date? = nil,
        unreadCount: Int = 0,
        isBusy: Bool = false,
        isArchived: Bool = false
    ) {
        self.project = project; self.subtitle = subtitle; self.secondarySubtitle = secondarySubtitle
        self.date = date; self.unreadCount = unreadCount; self.isBusy = isBusy; self.isArchived = isArchived
    }
    public var body: some View {
        HStack(alignment: .center, spacing: DS.Spacing.xl) {
            ProjectIcon(size: Self.iconSize, isBusy: isBusy)
            VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                HStack(alignment: .center, spacing: DS.Spacing.md) {
                    Text(project.name).font(.headline).foregroundStyle(.primary).lineLimit(1).layoutPriority(1)
                    if isArchived {
                        Text(L("已归档", "Archived")).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                            .padding(.horizontal, DS.Spacing.sm).padding(.vertical, DS.Spacing.xxs)
                            .background(.fill.tertiary, in: Capsule()).fixedSize()
                    }
                    Spacer(minLength: DS.Spacing.xs)
                    if let date {
                        Text(ChatTimeFormat.listStamp(date)).font(.subheadline).foregroundStyle(.secondary).lineLimit(1).fixedSize()
                    }
                }
                HStack(alignment: .center, spacing: DS.Spacing.md) {
                    if let secondarySubtitle {
                        VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                            Text(subtitle).lineLimit(1)
                            Text(secondarySubtitle).lineLimit(1)
                        }
                        .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        Text(subtitle).font(.subheadline).foregroundStyle(.secondary).lineSpacing(DS.Spacing.xxs)
                            .lineLimit(Self.previewLineLimit, reservesSpace: true).multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if unreadCount > 0 { UnreadCountBadge(count: unreadCount) }
                }
            }
        }
    }
}
/// 项目进展菜单项文案（双端共用）
public enum ProjectProgressMenuText {
    /// 菜单项标题
    public static let title = L("项目进展", "Project Progress")
    /// 菜单项副标题：进行中与受阻数量摘要
    public static func subtitle(for counts: ProjectProgressCounts) -> String {
        L("进行中 \(counts.doing) · 受阻 \(counts.blocked)", "\(counts.doing) doing · \(counts.blocked) blocked")
    }
}

/// 归档确认弹窗文案（Mac 与 iOS 共用，确认样式由各端原生弹窗承载）
public enum ProjectArchivePrompt {
    /// 弹窗标题
    public static func title(for project: Project) -> String { L("归档「\(project.name)」？", "Archive \"\(project.name)\"?") }
    /// 预检与确认弹窗正文：列出阻塞项并说明归档边界
    public static func message(for result: ProjectResult) -> String {
        let note = L("归档会停止项目内的话题并冻结看板，对话与历史记录会保留。", "Archiving stops the project's topics and freezes its board. Conversations and history are kept.")
        guard !result.blockers.isEmpty else { return note }
        return "\(L("以下事项仍在进行：", "Still in progress:"))\n" + result.blockers.joined(separator: "\n") + "\n" + note
    }
    /// 确认按钮文案
    public static let confirmTitle = L("归档", "Archive")
}
/// 项目摘要副标题文案（成员数与进展计数）
public enum ProjectSubtitle {
    /// 活跃项目列表用：Lead + 成员数 + 进展摘要
    public static func forOverview(_ overview: ProjectOverview) -> String {
        var parts: [String] = []
        if let lead = overview.leadName { parts.append(L("Lead：\(lead)", "Lead: \(lead)")) }
        parts.append(L("\(overview.memberCount) 位成员", "\(overview.memberCount) members"))
        if overview.progress.total > 0 { parts.append(L("\(overview.progress.total) 项进行中", "\(overview.progress.total) active")) }
        return parts.joined(separator: " · ")
    }
    /// 已归档项目列表用
    public static func forArchived(overview: ProjectOverview, serverName: String?) -> String {
        var parts: [String] = [L("已归档", "Archived")]
        if let lead = overview.leadName { parts.append(L("Lead：\(lead)", "Lead: \(lead)")) }
        if let serverName, !serverName.isEmpty { parts.append(serverName) }
        return parts.joined(separator: " · ")
    }
    /// 活跃项目第二行：优先最新动态，空项目回退占位文案
    public static func secondaryForOverview(_ overview: ProjectOverview) -> String {
        overview.latestActivityText ?? L("暂无动态", "No activity yet")
    }
    /// 已归档项目第二行：优先最新动态，回退成员数
    public static func secondaryForArchived(_ overview: ProjectOverview) -> String {
        overview.latestActivityText ?? L("\(overview.memberCount) 位成员", "\(overview.memberCount) members")
    }
}
