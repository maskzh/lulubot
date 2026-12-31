import LuluBotClient
import LuluBotCore
import LuluBotDesign
import Observation
import SwiftUI

/// iOS 项目 Tab 会话树状态：展开规则与 Mac 侧栏共用 `ProjectTreeExpansion`，另记已归档分区展开与待定位项目
@MainActor
@Observable
final class ProjectTreeState {
    var expansion = ProjectTreeExpansion()
    /// 已归档分区是否展开
    var showsArchived = false
    /// 待滚动定位的项目（搜索命中、深链、新建项目后），列表滚到后清空
    var revealTarget: ProjectHomeRef?

    /// 展开并定位到指定项目（已归档项目同时展开已归档分区）
    func reveal(_ home: ProjectHomeRef, isArchived: Bool) {
        expansion.expand(home)
        if isArchived { showsArchived = true }
        revealTarget = home
    }
}

/// 项目树父行：点整行展开 / 折叠，活跃项目行尾常驻「+」新建会话，折叠指示在最右端（与 Mac 侧栏项目行同构）
struct ProjectTreeParentRow: View {
    let data: ProjectListItemData
    /// 多服务器且未按单服筛选时展示的服务器名
    let serverName: String?
    let isExpanded: Bool
    let members: [ProjectMember]
    let remoteFiles: RemoteFiles?
    let onToggle: () -> Void
    let onNewThread: (Bot) -> Void

    /// 行尾图标按钮点击热区边长（与行最小高度一致）
    private static let accessoryHitSize: CGFloat = BotListRowMetrics.projectTreeRowMinHeight
    /// 行尾「+」图标尺寸
    private static let plusIconSize: CGFloat = DS.FontSize.lg
    /// 最右端折叠指示宽度（与行右内边距合起来贴齐列表右缘）
    private static let chevronWidth: CGFloat = DS.Spacing.xxl

    var body: some View {
        HStack(spacing: 0) {
            Button(action: onToggle) {
                HStack(spacing: DS.Spacing.xs) {
                    ProjectTreeHeaderLabel(data: data, isExpanded: isExpanded)
                    Spacer(minLength: DS.Spacing.xs)
                    if let serverName {
                        Text(serverName)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: Self.accessoryHitSize, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if data.project.status == .active {
                newThreadButton
            }
            Button(action: onToggle) {
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .frame(width: Self.chevronWidth, height: Self.accessoryHitSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isExpanded ? L("折叠", "Collapse") : L("展开", "Expand"))
        }
    }

    /// 「+」：单成员直接开草稿，多成员点开原生成员菜单
    @ViewBuilder
    private var newThreadButton: some View {
        if let bot = ProjectNewThreadMenu.directBot(for: members) {
            Button { onNewThread(bot) } label: {
                Image(systemName: "plus")
                    .font(.system(size: Self.plusIconSize, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: Self.accessoryHitSize, height: Self.accessoryHitSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L("新建会话", "New Session"))
        } else {
            NativeMenuButton(
                icon: .systemImage("plus"),
                iconSize: Self.plusIconSize,
                hitSize: Self.accessoryHitSize,
                accessibilityLabel: L("新建会话", "New Session"),
                isSecondary: true,
                menu: { ProjectNewThreadMenu.model(members: members, remoteFiles: remoteFiles) { bot in onNewThread(bot) } }
            )
        }
    }
}

/// 项目树会话子行：复用共享 `ProjectThreadRow`，左滑完成、右滑重命名，长按原生菜单（重命名 │ 终端 │ 完成）
struct ProjectTreeThreadRow: View {
    let session: EngineSession
    let row: ProjectHomeRow
    let isProjectActive: Bool
    let onOpen: () -> Void
    let onRename: (BotThread) -> Void

    private var canComplete: Bool {
        isProjectActive && !row.thread.isDefault && !row.thread.isDraft && !row.isClosed
    }

    private var canRename: Bool {
        isProjectActive && session.mirror.canRenameThread(row.thread)
    }

    var body: some View {
        Button(action: onOpen) {
            ProjectThreadRow(row: row)
                .equatable()
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .tint(.primary)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if canComplete {
                Button(L("完成", "Complete"), action: complete)
                    .tint(DS.SwipeAction.neutral)
            }
        }
        .swipeActions(edge: .leading, allowsFullSwipe: false) {
            if canRename {
                Button(L("重命名", "Rename")) { onRename(row.thread) }
                    .tint(DS.SwipeAction.neutral)
            }
        }
        .nativeContextActions { menu }
    }

    private func complete() {
        Task { @MainActor in _ = await session.closeThread(threadId: row.thread.id) }
    }

    /// 长按菜单：按编辑 / 打开方式 / 收尾分段，与 Mac 项目会话行菜单对齐
    private var menu: MenuModel {
        var editSection: [MenuElement] = []
        if canRename {
            editSection.append(.action(title: L("重命名", "Rename"), icon: .systemImage("pencil")) {
                onRename(row.thread)
            })
        }
        var openSection: [MenuElement] = []
        if let bot = row.bot, let entry = session.mirror.sessionTerminalEntry(platform: .iOS) {
            openSection.append(.action(title: entry.openTitle, icon: .systemImage(SessionTerminalEntry.symbolName)) {
                session.openInRex(bot, threadId: row.thread.id)
            })
        }
        var finishSection: [MenuElement] = []
        if canComplete {
            finishSection.append(.action(title: L("完成", "Complete"), icon: .systemImage("checkmark"), handler: complete))
        }
        return MenuModel.sectioned([editSection, openSection, finishSection])
    }
}

/// 项目展开后暂无会话占位行
struct ProjectTreeEmptyRow: View {
    var body: some View {
        Text(L("暂无会话", "No Sessions"))
            .font(.subheadline)
            .foregroundStyle(.tertiary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 已归档分区折叠头行
struct ProjectTreeArchivedHeaderRow: View {
    let count: Int
    let isExpanded: Bool
    let onToggle: () -> Void

    var body: some View {
        Button(action: onToggle) {
            HStack(spacing: DS.Spacing.xs) {
                Text(L("已归档 (\(count))", "Archived (\(count))"))
                    .font(.subheadline.weight(.semibold))
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .frame(width: DS.Spacing.xxl)
            }
            .foregroundStyle(.secondary)
            .frame(minHeight: BotListRowMetrics.projectTreeRowMinHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(isExpanded ? L("已展开", "Expanded") : L("已折叠", "Collapsed"))
    }
}

extension BotListRowMetrics {
    /// 项目树父行 / 占位行 / 已归档头行最小高度（对齐 HIG 最小可点区域 44pt）
    static let projectTreeRowMinHeight: CGFloat = 44
    /// 项目树父行 / 占位行 / 已归档头行内边距：右侧收窄，让折叠指示的图形右缘与会话行时间右缘对齐
    static let projectTreeRowInsets = EdgeInsets(
        top: DS.Spacing.xs,
        leading: rowHorizontalInset,
        bottom: DS.Spacing.xs,
        trailing: DS.Spacing.lg
    )
    /// 展开的项目父行内边距（亲近原则）：上方加大留白与上一组拉开，下方收掉，让项目名贴近自己的会话
    static let projectTreeExpandedParentInsets = EdgeInsets(
        top: DS.Spacing.lg,
        leading: rowHorizontalInset,
        bottom: 0,
        trailing: DS.Spacing.lg
    )
    /// 项目下首条会话行内边距：顶部收紧贴近项目名，其余同普通会话行
    static let projectFirstThreadRowInsets = EdgeInsets(
        top: DS.Spacing.xs,
        leading: rowHorizontalInset,
        bottom: DS.Spacing.xl,
        trailing: rowHorizontalInset
    )
    /// 「暂无会话」占位行内边距：紧贴项目父行，只留底部呼吸
    static let projectTreeEmptyRowInsets = EdgeInsets(
        top: 0,
        leading: rowHorizontalInset,
        bottom: DS.Spacing.lg,
        trailing: DS.Spacing.lg
    )
    /// 项目会话子行内边距（沿用原项目主页会话行的舒展节奏）
    static let projectThreadRowInsets = EdgeInsets(
        top: DS.Spacing.xl,
        leading: rowHorizontalInset,
        bottom: DS.Spacing.xl,
        trailing: rowHorizontalInset
    )
}

extension View {
    /// 项目树非会话行外观：通栏白底、列表顶部不画分隔线，父行展开时隐藏与首条会话之间的分隔线；
    /// 分隔线两端与会话行对齐（左缘对齐正文起点，右缘补回收窄的右内边距）
    func projectTreeRowChrome(
        isFirst: Bool,
        hidesBottomSeparator: Bool = false,
        insets: EdgeInsets = BotListRowMetrics.projectTreeRowInsets
    ) -> some View {
        var hidden: VerticalEdge.Set = []
        if isFirst { hidden.insert(.top) }
        if hidesBottomSeparator { hidden.insert(.bottom) }
        return alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
            .alignmentGuide(.listRowSeparatorTrailing) {
                $0[.trailing] - (BotListRowMetrics.rowHorizontalInset - insets.trailing)
            }
            .listRowInsets(insets)
            .listRowSeparator(hidden.isEmpty ? .automatic : .hidden, edges: hidden.isEmpty ? .all : hidden)
            .listRowBackground(DS.Surface.pageBackground)
    }
}

/// 项目分组线：项目内最后一条会话的分隔线从行左缘起通栏，与项目父行分隔线同宽
struct ProjectTreeGroupSeparator: ViewModifier {
    let isEnabled: Bool

    func body(content: Content) -> some View {
        if isEnabled {
            content.alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
        } else {
            content
        }
    }
}
