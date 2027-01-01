import LuluBotClient
import LuluBotCore
import SwiftUI

/// 项目列表「更多」菜单（Mac 与 iOS 共用：排序方式 + 多服服务器筛选）
@MainActor
public enum ProjectMoreMenu {
    /// 构建项目页「更多」菜单
    public static func model(
        selectedSort: ProjectSortOrder,
        onSelectSort: @escaping @MainActor (ProjectSortOrder) -> Void,
        servers: [ServerFilterMenuItem] = [],
        selectedServerId: String? = nil,
        onSelectServer: @escaping @MainActor (String?) -> Void = { _ in }
    ) -> MenuModel {
        let sortItems = ProjectSortOrder.allCases.map { order in
            MenuElement.action(
                title: order.title,
                icon: .systemImage(order.symbolName),
                isChecked: order == selectedSort
            ) {
                onSelectSort(order)
            }
        }
        var elements: [MenuElement] = [
            .group(title: L("排序方式", "Sort By"), sortItems)
        ]
        if let serverGroup = ListMoreMenu.serverFilterGroup(
            servers: servers,
            selectedServerId: selectedServerId,
            onSelectServer: onSelectServer
        ) {
            elements.append(serverGroup)
        }
        return MenuModel(elements: elements)
    }
}

/// 制品列表「更多」菜单（Mac 与 iOS 共用：类型筛选 + 排序方式 + 多服服务器筛选）
@MainActor
public enum ArtifactMoreMenu {
    /// 构建制品页「更多」菜单
    public static func model(
        selectedSort: ArtifactSortOrder,
        onSelectSort: @escaping @MainActor (ArtifactSortOrder) -> Void,
        selectedKind: ArtifactKindFilter,
        countForKind: (ArtifactKindFilter) -> Int,
        onSelectKind: @escaping @MainActor (ArtifactKindFilter) -> Void,
        servers: [ServerFilterMenuItem] = [],
        selectedServerId: String? = nil,
        onSelectServer: @escaping @MainActor (String?) -> Void = { _ in }
    ) -> MenuModel {
        let sortItems = ArtifactSortOrder.allCases.map { order in
            MenuElement.action(
                title: order.title,
                icon: .systemImage(order.symbolName),
                isChecked: order == selectedSort
            ) {
                onSelectSort(order)
            }
        }
        let kindItems = ArtifactKindFilter.allCases.map { option in
            MenuElement.action(
                title: "\(option.title) \(countForKind(option))",
                icon: .systemImage(option.symbolName),
                isChecked: option == selectedKind
            ) {
                onSelectKind(option)
            }
        }
        var elements: [MenuElement] = [
            .group(title: L("类型", "Type"), kindItems),
            .group(title: L("排序方式", "Sort By"), sortItems),
        ]
        if let serverGroup = ListMoreMenu.serverFilterGroup(
            servers: servers,
            selectedServerId: selectedServerId,
            onSelectServer: onSelectServer
        ) {
            elements.append(serverGroup)
        }
        return MenuModel(elements: elements)
    }
}

/// 项目名旁「有等你确认的会话」静态橙点（项目图标为负责人头像，待确认只靠它提示）
public struct ProjectWaitingDot: View {
    public init() {}
    public var body: some View {
        Circle()
            .fill(DS.StatusColor.blocked)
            .frame(width: DS.Control.projectWaitingDotSize, height: DS.Control.projectWaitingDotSize)
            .accessibilityLabel(L("有等你确认的会话", "Needs your confirmation"))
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

/// 项目列表行（共享）：名称（待确认时附橙点）、副标题、时间、未读与归档标记
public struct ProjectListRow: View {
    let project: Project
    let subtitle: String
    /// 结构化第二行摘要；为空时副标题按固定两行占位展示
    let secondarySubtitle: String?
    let date: Date?
    let unreadCount: Int
    let hasWaitingConfirmation: Bool
    let isArchived: Bool
    /// 摘要预览固定行数
    private static let previewLineLimit = 2
    public init(
        project: Project,
        subtitle: String,
        secondarySubtitle: String? = nil,
        date: Date? = nil,
        unreadCount: Int = 0,
        hasWaitingConfirmation: Bool = false,
        isArchived: Bool = false
    ) {
        self.project = project; self.subtitle = subtitle; self.secondarySubtitle = secondarySubtitle
        self.date = date; self.unreadCount = unreadCount
        self.hasWaitingConfirmation = hasWaitingConfirmation; self.isArchived = isArchived
    }
    public var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.xs) {
            HStack(alignment: .center, spacing: DS.Spacing.md) {
                Text(project.name).font(.headline).foregroundStyle(.primary).lineLimit(1).layoutPriority(1)
                if hasWaitingConfirmation { ProjectWaitingDot() }
                if isArchived {
                    Text(L("已归档", "Archived")).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                        .padding(.horizontal, DS.Spacing.sm).padding(.vertical, DS.Spacing.xxs)
                        .background(DS.Surface.infoBadgeFill, in: Capsule()).fixedSize()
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

/// 项目图标（Mac 与 iOS 共用）：连续圆角方块（与 Bot 圆形头像从形状上区分层级）+ 项目名首字，右下角叠负责人小头像角标
public struct ProjectIconTile: View {
    let name: String
    let lead: Bot?
    let size: CGFloat
    /// 角标描边底色层（自下而上叠放，合成后与所在行底色一致，让角标与方块之间留出缝隙）
    let rimStyles: [AnyShapeStyle]

    /// 方块圆角占边长比例（连续圆角，接近系统 App 图标观感）
    private static let cornerRatio: CGFloat = 0.28
    /// 首字字号占边长比例
    private static let glyphRatio: CGFloat = 0.46
    /// 负责人角标直径占边长比例
    private static let badgeRatio: CGFloat = 0.5
    /// 角标向右下溢出方块的距离占边长比例
    private static let badgeOverhangRatio: CGFloat = 0.14

    public init(name: String, lead: Bot?, size: CGFloat, rimStyles: [AnyShapeStyle]) {
        self.name = name
        self.lead = lead
        self.size = size
        self.rimStyles = rimStyles
    }

    /// 项目名首字（去掉首尾空白，拉丁字母转大写）
    private var initial: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).first.map { String($0).uppercased() } ?? ""
    }

    public var body: some View {
        RoundedRectangle(cornerRadius: size * Self.cornerRatio, style: .continuous)
            .fill(DS.Surface.projectTileFill)
            .overlay {
                Text(initial)
                    .font(.system(size: size * Self.glyphRatio, weight: .semibold))
                    .foregroundStyle(.primary)
            }
            .frame(width: size, height: size)
            .overlay(alignment: .bottomTrailing) {
                if let lead {
                    BotAvatar(bot: lead, size: size * Self.badgeRatio)
                        .padding(DS.Avatar.stackedRimWidth)
                        .background {
                            ZStack {
                                ForEach(rimStyles.indices, id: \.self) { Circle().fill(rimStyles[$0]) }
                            }
                        }
                        .offset(x: size * Self.badgeOverhangRatio, y: size * Self.badgeOverhangRatio)
                }
            }
            .accessibilityHidden(true)
    }
}

/// 项目会话树父行标题（Mac 侧栏与 iOS 项目 Tab 共用）：项目图标 + 项目名 + 等你确认橙点 + 折叠时的项目未读数 + 定时任务标签，可选第二行元信息；
/// 图标在与会话行头像同宽的列内居中，项目名与会话标题同列对齐
public struct ProjectTreeHeaderLabel: View {
    let data: ProjectListItemData
    let isExpanded: Bool
    /// 项目图标边长（比会话行头像小一档，靠尺寸与形状区分层级）
    let avatarSize: CGFloat
    /// 头像列宽（等于会话行头像尺寸）
    let avatarColumnWidth: CGFloat
    /// 头像列与项目名间距（等于会话行头像与标题间距）
    let avatarSpacing: CGFloat
    /// 项目图标角标描边底色层（自下而上叠放，合成后与所在行底色一致）
    let rimStyles: [AnyShapeStyle]
    /// 第二行元信息（会话数等），nil 时单行
    let subtitle: String?

    public init(
        data: ProjectListItemData,
        isExpanded: Bool,
        avatarSize: CGFloat,
        avatarColumnWidth: CGFloat,
        avatarSpacing: CGFloat,
        rimStyles: [AnyShapeStyle],
        subtitle: String? = nil
    ) {
        self.data = data
        self.isExpanded = isExpanded
        self.avatarSize = avatarSize
        self.avatarColumnWidth = avatarColumnWidth
        self.avatarSpacing = avatarSpacing
        self.rimStyles = rimStyles
        self.subtitle = subtitle
    }

    /// 项目负责人（缺失时回退成员首位）
    private var leadBot: Bot? {
        data.memberBots.first { $0.id == data.project.leadBotId } ?? data.memberBots.first
    }

    /// 项目行未读数字：展开时未读已在会话行上展示，项目行不再重复显示
    public static func showsUnreadBadge(unreadCount: Int, isExpanded: Bool) -> Bool {
        unreadCount > 0 && !isExpanded
    }

    public var body: some View {
        HStack(spacing: avatarSpacing) {
            ProjectIconTile(name: data.project.name, lead: leadBot, size: avatarSize, rimStyles: rimStyles)
                .frame(width: avatarColumnWidth)
            VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                titleRow
                if let subtitle {
                    Text(subtitle)
                        .font(DS.Typography.listMeta)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
    }

    private var titleRow: some View {
        HStack(spacing: DS.Spacing.xs) {
            Text(data.project.name)
                .font(DS.Typography.listTitle)
                .foregroundStyle(.primary)
                .lineLimit(1)
            if data.hasWaitingConfirmation { ProjectWaitingDot() }
            // 未读红点紧跟项目名，与右侧快捷按钮保持舒适间距，长标题正常截断
            if Self.showsUnreadBadge(unreadCount: data.unreadCount, isExpanded: isExpanded) {
                UnreadCountBadge(count: data.unreadCount)
            }
            BotScheduleBadge(
                enabledCount: data.enabledScheduleCount,
                alertLevel: data.hasFailedSchedule ? .warning : nil
            )
        }
    }
}
