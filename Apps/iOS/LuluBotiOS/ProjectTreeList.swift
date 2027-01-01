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

/// 项目行（分组卡片首行）：项目图标 + 项目名 / 元信息（会话数 · 工作中 · 服务器），
/// 活跃项目行尾系统纯图标「+」新建会话，最右折叠箭头；点按整行（「+」以外）折叠 / 展开
struct ProjectTreeParentRow: View {
    let data: ProjectListItemData
    /// 多服务器且未按单服筛选时展示的服务器名
    let serverName: String?
    let isExpanded: Bool
    let members: [ProjectMember]
    let remoteFiles: RemoteFiles?
    let onNewThread: (Bot) -> Void
    let onToggle: () -> Void

    /// 「+」图标尺寸（两种实现同尺寸同字重）
    private static let plusIconSize: CGFloat = DS.FontSize.xl
    /// 「+」点击热区边长（对齐 HIG 最小可点区域 44pt）
    private static let plusHitSize: CGFloat = 44

    var body: some View {
        HStack(spacing: DS.Spacing.xs) {
            ProjectTreeHeaderLabel(
                data: data,
                isExpanded: isExpanded,
                avatarSize: DS.Avatar.lg,
                avatarColumnWidth: DS.Avatar.xl,
                avatarSpacing: DS.Spacing.lg,
                rimColor: DS.Surface.groupedCardBackground,
                subtitle: data.treeSubtitle(serverName: serverName)
            )
            .frame(maxWidth: .infinity, alignment: .leading)
            if data.project.status == .active {
                newThreadButton
            }
            ProjectTreeChevron(isExpanded: isExpanded)
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onToggle)
        .accessibilityAddTraits(.isButton)
    }

    /// 「+」：单成员直接开草稿，多成员点开原生成员菜单；两种实现都用常规字重系统图标、主前景色
    @ViewBuilder
    private var newThreadButton: some View {
        if let bot = ProjectNewThreadMenu.directBot(for: members) {
            Button { onNewThread(bot) } label: {
                Image(systemName: "plus")
                    .font(.system(size: Self.plusIconSize))
                    .foregroundStyle(Color.primary)
                    .frame(width: Self.plusHitSize, height: Self.plusHitSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(L("新建会话", "New Session"))
        } else {
            NativeMenuButton(
                icon: .systemImage("plus"),
                iconSize: Self.plusIconSize,
                hitSize: Self.plusHitSize,
                accessibilityLabel: L("新建会话", "New Session"),
                menu: { ProjectNewThreadMenu.model(members: members, remoteFiles: remoteFiles) { bot in onNewThread(bot) } }
            )
        }
    }
}

/// 折叠箭头：同系统 `DisclosureGroup` 的 `chevron.right`，展开时转向下
struct ProjectTreeChevron: View {
    let isExpanded: Bool

    var body: some View {
        Image(systemName: "chevron.right")
            .font(.body.weight(.medium))
            .foregroundStyle(Color.primary)
            .rotationEffect(.degrees(isExpanded ? 90 : 0))
    }
}

/// 已归档卡片首行：「已归档 (N)」+ 折叠箭头，点按整行折叠 / 展开
struct ProjectTreeArchivedRow: View {
    let count: Int
    let isExpanded: Bool
    let onToggle: () -> Void

    var body: some View {
        HStack {
            Text(L("已归档 (\(count))", "Archived (\(count))"))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            ProjectTreeChevron(isExpanded: isExpanded)
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onToggle)
        .accessibilityAddTraits(.isButton)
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
