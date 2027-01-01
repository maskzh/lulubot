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

/// 项目搜索结果行内容（Mac 侧栏搜索与 iOS 搜索共用）：项目图标 + 名称（待确认时附橙点）+ 最近活跃时间，第二行最紧要会话动态 + 未读；
/// 两端只在尺寸档位上不同，选中 / 悬停等交互外壳由各端包裹
public struct ProjectListRow: View {
    /// 行尺寸档位
    public struct Metrics: Equatable, Sendable {
        /// 图标列宽（与同列表其他结果行的头像 / 图标列对齐）
        let iconColumnWidth: CGFloat
        /// 项目图标边长（比图标列小一档，给负责人角标留出溢出空间）
        let iconSize: CGFloat
        /// 标题行与第二行间距
        let lineSpacing: CGFloat
        /// 行内元素间距
        let itemSpacing: CGFloat
        /// 第二行摘要固定行数
        let previewLineLimit: Int

        /// iOS 搜索：宽松间距、两行摘要（对齐会话搜索结果的两行节奏）
        public static let list = Metrics(iconColumnWidth: DS.Avatar.xl, iconSize: DS.Avatar.lg, lineSpacing: DS.Spacing.xs, itemSpacing: DS.Spacing.md, previewLineLimit: 2)
        /// Mac 侧栏搜索：紧凑间距、单行摘要
        public static let sidebar = Metrics(iconColumnWidth: DS.Avatar.xl, iconSize: DS.Avatar.lg, lineSpacing: DS.Spacing.xxs, itemSpacing: DS.Spacing.xs, previewLineLimit: 1)
    }

    let data: ProjectListItemData
    let metrics: Metrics
    /// 负责人角标描边色（与所在行底色一致）
    let rimColor: Color

    public init(data: ProjectListItemData, metrics: Metrics, rimColor: Color) {
        self.data = data
        self.metrics = metrics
        self.rimColor = rimColor
    }

    public var body: some View {
        HStack(alignment: .center, spacing: DS.Spacing.lg) {
            ProjectIconTile(overview: data.overview, size: metrics.iconSize, rimColor: rimColor)
                .frame(width: metrics.iconColumnWidth)
            VStack(alignment: .leading, spacing: metrics.lineSpacing) {
                HStack(alignment: .center, spacing: metrics.itemSpacing) {
                    Text(data.project.name).font(.headline).foregroundStyle(.primary).lineLimit(1).layoutPriority(1)
                    if data.hasWaitingConfirmation { ProjectWaitingDot() }
                    Spacer(minLength: metrics.itemSpacing)
                    if let date = data.latestActivity {
                        Text(ChatTimeFormat.listStamp(date)).font(.subheadline).foregroundStyle(.secondary).lineLimit(1).fixedSize()
                    }
                }
                HStack(alignment: .center, spacing: metrics.itemSpacing) {
                    Text(data.cleanSubtitle)
                        .foregroundStyle(.secondary)
                        .fixedPreviewLines(metrics.previewLineLimit, font: .subheadline)
                    if data.unreadCount > 0 { UnreadCountBadge(count: data.unreadCount) }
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

/// 项目会话树父行标题（Mac 侧栏与 iOS 项目 Tab 共用）：项目图标 + 项目名 + 等你确认橙点 + 折叠时的项目未读数 + 定时任务标签，第二行元信息；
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
    /// 项目图标角标描边色（与所在行底色一致）
    let rimColor: Color
    /// 第二行元信息末尾的服务器名（多服务器且未筛选时传入）
    let serverName: String?

    public init(
        data: ProjectListItemData,
        isExpanded: Bool,
        avatarSize: CGFloat,
        avatarColumnWidth: CGFloat,
        avatarSpacing: CGFloat,
        rimColor: Color,
        serverName: String?
    ) {
        self.data = data
        self.isExpanded = isExpanded
        self.avatarSize = avatarSize
        self.avatarColumnWidth = avatarColumnWidth
        self.avatarSpacing = avatarSpacing
        self.rimColor = rimColor
        self.serverName = serverName
    }

    /// 项目行未读数字：展开时未读已在会话行上展示，项目行不再重复显示
    public static func showsUnreadBadge(unreadCount: Int, isExpanded: Bool) -> Bool {
        unreadCount > 0 && !isExpanded
    }

    public var body: some View {
        HStack(spacing: avatarSpacing) {
            ProjectIconTile(overview: data.overview, size: avatarSize, rimColor: rimColor)
                .frame(width: avatarColumnWidth)
            VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                titleRow
                Text(data.treeSubtitle(serverName: serverName))
                    .font(DS.Typography.listMeta)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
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
