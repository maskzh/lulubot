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

/// 项目分组头（吸顶）：整条不透明浅灰分组带，左侧项目图标 + 项目名 / 元信息（会话数 · 工作中 · 服务器），
/// 右侧带圆底的「+」新建会话与折叠指示；点分组头其余区域展开 / 折叠
struct ProjectTreeParentRow: View {
    let data: ProjectListItemData
    /// 多服务器且未按单服筛选时展示的服务器名
    let serverName: String?
    let isExpanded: Bool
    let members: [ProjectMember]
    let remoteFiles: RemoteFiles?
    let onToggle: () -> Void
    let onNewThread: (Bot) -> Void

    /// 「+」圆形按钮直径（与输入框按钮同档，不压过项目图标）
    private static let plusButtonSize: CGFloat = DS.Control.composerButtonSize
    /// 「+」图标尺寸
    private static let plusIconSize: CGFloat = DS.FontSize.lg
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
                    rimColor: DS.Surface.groupHeaderFill,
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
        .frame(maxWidth: .infinity)
        .background(DS.Surface.groupHeaderFill)
        .textCase(nil)
        // 分区头默认次要色：显式恢复主前景，项目名为一级标题
        .foregroundStyle(.primary)
    }

    /// 「+」：抬起的圆形按钮（高频操作），单成员直接开草稿，多成员点开原生成员菜单
    @ViewBuilder
    private var newThreadButton: some View {
        ZStack {
            Circle().fill(DS.Surface.sidebarSegmentFill)
            if let bot = ProjectNewThreadMenu.directBot(for: members) {
                Button { onNewThread(bot) } label: {
                    Image(systemName: "plus")
                        .font(.system(size: Self.plusIconSize, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: Self.plusButtonSize, height: Self.plusButtonSize)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
            } else {
                NativeMenuButton(
                    icon: .systemImage("plus"),
                    iconSize: Self.plusIconSize,
                    hitSize: Self.plusButtonSize,
                    accessibilityLabel: L("新建会话", "New Session"),
                    menu: { ProjectNewThreadMenu.model(members: members, remoteFiles: remoteFiles) { bot in onNewThread(bot) } }
                )
            }
        }
        .frame(width: Self.plusButtonSize, height: Self.plusButtonSize)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(L("新建会话", "New Session"))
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
    /// 项目分组头内边距：左对齐列表正文边缘，右侧收窄让折叠指示贴近右缘
    static let projectGroupHeaderPadding = EdgeInsets(
        top: DS.Spacing.md,
        leading: rowHorizontalInset,
        bottom: DS.Spacing.md,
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
