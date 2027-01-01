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

/// 项目分组头（吸顶）：左右留边的浅灰圆角分组块，左侧项目图标 + 项目名 / 元信息（会话数 · 工作中 · 服务器），
/// 右侧系统圆形按钮「+」新建会话与折叠指示；点分组头其余区域展开 / 折叠
struct ProjectTreeParentRow: View {
    let data: ProjectListItemData
    /// 多服务器且未按单服筛选时展示的服务器名
    let serverName: String?
    let isExpanded: Bool
    let members: [ProjectMember]
    let remoteFiles: RemoteFiles?
    let onToggle: () -> Void
    let onNewThread: (Bot) -> Void

    /// 多成员「+」（UIKit 系统 tinted 按钮）直径：与单成员 SwiftUI `.bordered` `.small` 圆形按钮的系统尺寸一致
    private static let plusButtonSize: CGFloat = DS.Control.smallIconButtonSize
    /// 「+」图标尺寸
    private static let plusIconSize: CGFloat = DS.FontSize.base
    /// 折叠指示宽度
    private static let chevronWidth: CGFloat = DS.Spacing.xxl

    var body: some View {
        HStack(spacing: DS.Spacing.md) {
            Button(action: onToggle) {
                ProjectTreeHeaderLabel(
                    data: data,
                    isExpanded: isExpanded,
                    avatarSize: DS.Avatar.lg,
                    avatarColumnWidth: DS.Avatar.xl,
                    avatarSpacing: DS.Spacing.lg,
                    rimStyles: [AnyShapeStyle(DS.Surface.pageBackground), DS.Surface.groupHeaderFill],
                    subtitle: data.treeSubtitle(serverName: serverName)
                )
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if data.project.status == .active {
                newThreadButton
            }
            Button(action: onToggle) {
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .frame(width: Self.chevronWidth, height: Self.plusButtonSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isExpanded ? L("折叠", "Collapse") : L("展开", "Expand"))
        }
        .padding(BotListRowMetrics.projectGroupHeaderPadding)
        .background(
            DS.Surface.groupHeaderFill,
            in: RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous)
        )
        .padding(BotListRowMetrics.projectGroupHeaderMargin)
        // 吸顶时圆角外侧用页面底色遮住下方滚动内容
        .background(DS.Surface.pageBackground)
        .textCase(nil)
        // 分区头默认次要色：显式恢复主前景，项目名为一级标题
        .foregroundStyle(.primary)
    }

    /// 「+」：系统圆形按钮（高频操作），单成员直接开草稿，多成员点开原生成员菜单
    @ViewBuilder
    private var newThreadButton: some View {
        if let bot = ProjectNewThreadMenu.directBot(for: members) {
            Button { onNewThread(bot) } label: {
                Image(systemName: "plus")
                    .font(.system(size: Self.plusIconSize, weight: .semibold))
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.circle)
            .controlSize(.small)
            .tint(.primary)
            .accessibilityLabel(L("新建会话", "New Session"))
        } else {
            NativeMenuButton(
                icon: .systemImage("plus"),
                iconSize: Self.plusIconSize,
                hitSize: Self.plusButtonSize,
                accessibilityLabel: L("新建会话", "New Session"),
                isBordered: true,
                menu: { ProjectNewThreadMenu.model(members: members, remoteFiles: remoteFiles) { bot in onNewThread(bot) } }
            )
        }
    }
}

/// 已归档分组头：次要色文字 + 折叠指示，点按展开 / 折叠已归档项目
struct ProjectTreeArchivedHeader: View {
    let count: Int
    let isExpanded: Bool
    let onToggle: () -> Void

    var body: some View {
        Button(action: onToggle) {
            HStack(spacing: DS.Spacing.xs) {
                Text(L("已归档 (\(count))", "Archived (\(count))"))
                    .font(DS.Typography.sectionHeader)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .frame(width: DS.Spacing.xxl)
            }
            .foregroundStyle(.secondary)
            .padding(BotListRowMetrics.projectGroupHeaderPadding)
            .padding(BotListRowMetrics.projectGroupHeaderMargin)
            .frame(maxWidth: .infinity)
            .background(DS.Surface.pageBackground)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .textCase(nil)
        .accessibilityValue(isExpanded ? L("已展开", "Expanded") : L("已折叠", "Collapsed"))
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

extension BotListRowMetrics {
    /// 项目分组块外边距：左右离屏幕边缘留白，上下与会话行轻微拉开
    static let projectGroupHeaderMargin = EdgeInsets(
        top: DS.Spacing.xs,
        leading: DS.Spacing.md,
        bottom: DS.Spacing.xs,
        trailing: DS.Spacing.md
    )
    /// 项目分组块内边距：外边距 + 左内边距恰好等于列表正文边缘，项目图标列与会话头像列对齐
    static let projectGroupHeaderPadding = EdgeInsets(
        top: DS.Spacing.md,
        leading: rowHorizontalInset - DS.Spacing.md,
        bottom: DS.Spacing.md,
        trailing: DS.Spacing.sm
    )
    /// 项目会话子行内边距（沿用原项目主页会话行的舒展节奏）
    static let projectThreadRowInsets = EdgeInsets(
        top: DS.Spacing.xl,
        leading: rowHorizontalInset,
        bottom: DS.Spacing.xl,
        trailing: rowHorizontalInset
    )
}
