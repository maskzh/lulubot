import LuluBotClient
import LuluBotCore
import SwiftUI

/// 排序与筛选共用菜单里的服务器选项描述（Mac 与 iOS 共用）
public struct ServerFilterMenuItem: Equatable, Sendable {
    public let id: String
    public let title: String
    public let symbolName: String

    public init(id: String, title: String, symbolName: String) {
        self.id = id
        self.title = title
        self.symbolName = symbolName
    }
}

/// 项目与制品「更多」菜单的共享元信息与分段构建辅助（Mac 与 iOS 顶栏共用）
@MainActor
public enum ListMoreMenu {
    /// 「更多」按钮统一 SF Symbol
    public static let symbolName = "ellipsis"
    /// 「更多」按钮统一文案（无障碍标签与提示共用）
    public static var buttonTitle: String { L("更多", "More") }

    /// 多服务器时构造「服务器」筛选分组；单服返回 nil
    static func serverFilterGroup(
        servers: [ServerFilterMenuItem],
        selectedServerId: String?,
        onSelectServer: @escaping @MainActor (String?) -> Void
    ) -> MenuElement? {
        guard servers.count >= 2 else { return nil }
        var items: [MenuElement] = [
            .action(
                title: L("全部", "All"),
                icon: .systemImage(ServerIcon.cloud.symbolName),
                isChecked: selectedServerId == nil
            ) {
                onSelectServer(nil)
            }
        ]
        for server in servers {
            items.append(.action(
                title: server.title,
                icon: .systemImage(server.symbolName),
                isChecked: selectedServerId == server.id
            ) {
                onSelectServer(server.id)
            })
        }
        return .group(title: L("服务器", "Server"), items)
    }
}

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

/// 制品列表「更多」菜单（Mac 与 iOS 共用：排序方式 + 类型筛选 + 多服服务器筛选）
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
            .group(title: L("排序方式", "Sort By"), sortItems),
            .group(title: L("类型", "Type"), kindItems),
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

/// 项目圆角方形图标（与长期 Bot 圆形头像区分；品牌浅底 + 项目名首字，空名回退文件夹符号，只有等你确认时显示静态橙色圆点，不显示忙碌呼吸角标）
public struct ProjectIcon: View {
    let name: String
    let size: CGFloat
    /// 是否存在等你确认的话题（静态橙色圆点）
    let hasWaitingConfirmation: Bool
    /// 首字字号占图标边长的比例
    public static let initialFontRatio: CGFloat = 0.46
    /// 空项目名回退文件夹符号占图标边长的比例
    public static let symbolRatio: CGFloat = 0.46
    /// 圆角半径占图标边长的比例（连续圆角方形，区别于 Bot 圆形头像；全端统一不开放覆盖）
    public static let cornerRadiusRatio: CGFloat = 0.24
    /// 按图标边长等比派生的连续圆角半径
    var cornerRadius: CGFloat { size * Self.cornerRadiusRatio }
    public init(
        name: String,
        size: CGFloat,
        hasWaitingConfirmation: Bool = false
    ) {
        self.name = name
        self.size = size
        self.hasWaitingConfirmation = hasWaitingConfirmation
    }
    /// 项目名首字：去首尾空白后取首字符，拉丁字母转大写；空串返回 nil
    public static func initial(for name: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first else { return nil }
        return String(first).uppercased()
    }
    /// 项目图标徽标状态：仅等你确认时为阻塞橙点，其余无状态角标（不显示忙碌呼吸态）
    var badgeState: BotRuntimeState {
        hasWaitingConfirmation ? .blocked : .offline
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
        hasWaitingConfirmation: Bool = false,
        isArchived: Bool = false
    ) {
        self.project = project; self.subtitle = subtitle; self.secondarySubtitle = secondarySubtitle
        self.date = date; self.unreadCount = unreadCount
        self.hasWaitingConfirmation = hasWaitingConfirmation; self.isArchived = isArchived
    }
    public var body: some View {
        HStack(alignment: .center, spacing: DS.Spacing.lg) {
            ProjectIcon(
                name: project.name,
                size: Self.iconSize,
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
