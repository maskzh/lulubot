import LuluBotClient
import LuluBotCore
import SwiftUI

/// 项目圆角方形图标（与长期 Bot 圆形头像区分；品牌浅底 + 项目名首字，空名回退文件夹符号，徽标表示等你确认 / 忙碌）
public struct ProjectIcon: View {
    let name: String
    let size: CGFloat
    let isBusy: Bool
    /// 是否存在等你确认的话题（橙色圆点，优先于忙碌点）
    let hasWaitingConfirmation: Bool
    let cornerRadius: CGFloat
    /// 首字字号占图标边长的比例
    private static let initialFontRatio: CGFloat = 0.46
    /// 空项目名回退文件夹符号占图标边长的比例
    private static let symbolRatio: CGFloat = 0.46
    /// 默认圆角半径占图标边长的比例（连续圆角方形，区别于 Bot 圆形头像）
    private static let cornerRadiusRatio: CGFloat = 0.24
    public init(
        name: String,
        size: CGFloat,
        isBusy: Bool = false,
        hasWaitingConfirmation: Bool = false,
        cornerRadius: CGFloat? = nil
    ) {
        self.name = name
        self.size = size
        self.isBusy = isBusy
        self.hasWaitingConfirmation = hasWaitingConfirmation
        self.cornerRadius = cornerRadius ?? size * Self.cornerRadiusRatio
    }
    /// 项目名首字：去首尾空白后取首字符，拉丁字母转大写；空串返回 nil
    public static func initial(for name: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first else { return nil }
        return String(first).uppercased()
    }
    private var badgeState: BotRuntimeState {
        if hasWaitingConfirmation { return .blocked }
        return isBusy ? .working : .offline
    }
    public var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(BrandTheme.subtleTintFill)
            .frame(width: size, height: size)
            .overlay {
                if let initial = Self.initial(for: name) {
                    Text(initial)
                        .font(.system(size: size * Self.initialFontRatio, weight: .semibold, design: .rounded))
                        .foregroundStyle(BrandTheme.accent)
                        .lineLimit(1)
                } else {
                    Image(systemName: "folder.fill")
                        .font(.system(size: size * Self.symbolRatio, weight: .semibold))
                        .foregroundStyle(BrandTheme.accent)
                }
            }
            .botStatusBadge(state: badgeState, avatarSize: size).accessibilityHidden(true)
    }
}

/// 项目成员身份标签（负责人 / 成员）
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
        case .lead: return L("负责人", "Lead")
        case .projectRole, .invited: return L("成员", "Member")
        }
    }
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
    let hasWaitingConfirmation: Bool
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
        hasWaitingConfirmation: Bool = false,
        isArchived: Bool = false
    ) {
        self.project = project; self.subtitle = subtitle; self.secondarySubtitle = secondarySubtitle
        self.date = date; self.unreadCount = unreadCount; self.isBusy = isBusy
        self.hasWaitingConfirmation = hasWaitingConfirmation; self.isArchived = isArchived
    }
    public var body: some View {
        HStack(alignment: .center, spacing: DS.Spacing.xl) {
            ProjectIcon(
                name: project.name,
                size: Self.iconSize,
                isBusy: isBusy,
                hasWaitingConfirmation: hasWaitingConfirmation
            )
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
                        Text(subtitle)
                            .foregroundStyle(.secondary)
                            .fixedPreviewLines(Self.previewLineLimit, font: .subheadline)
                    }
                    if unreadCount > 0 { UnreadCountBadge(count: unreadCount) }
                }
            }
        }
    }
}

/// 归档确认弹窗文案（Mac 与 iOS 共用，确认样式由各端原生弹窗承载）
public enum ProjectArchivePrompt {
    /// 弹窗标题
    public static func title(for project: Project) -> String { L("归档「\(project.name)」？", "Archive \"\(project.name)\"?") }
    /// 预检与确认弹窗正文：列出阻塞项并说明归档边界
    public static func message(for result: ProjectResult) -> String {
        let note = L("归档会停止项目内的会话并冻结看板，对话与历史记录会保留。", "Archiving stops the project's sessions and freezes its board. Chats and history are kept.")
        guard !result.blockers.isEmpty else { return note }
        return "\(L("以下事项仍在进行：", "Still in progress:"))\n" + result.blockers.joined(separator: "\n") + "\n" + note
    }
    /// 确认按钮文案
    public static let confirmTitle = L("归档", "Archive")
}
