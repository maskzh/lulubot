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

/// 项目分区头（项目行）：名称、等你确认橙点、折叠时的未读，活跃项目行尾常驻「+」新建会话；
/// 折叠箭头、点按切换与动画由系统可折叠分区 `Section(isExpanded:)` 提供
struct ProjectTreeParentRow: View {
    let data: ProjectListItemData
    /// 多服务器且未按单服筛选时展示的服务器名
    let serverName: String?
    let isExpanded: Bool
    let members: [ProjectMember]
    let remoteFiles: RemoteFiles?
    let onNewThread: (Bot) -> Void

    /// 行尾「+」点击热区高度（对齐 HIG 最小可点区域 44pt）
    private static let accessoryHitSize: CGFloat = 44
    /// 行尾「+」点击热区宽度：比高度窄，并与系统折叠箭头隔开，避免点箭头误触新建
    private static let accessoryHitWidth: CGFloat = 32
    /// 行尾「+」图标尺寸
    private static let plusIconSize: CGFloat = DS.FontSize.lg

    var body: some View {
        HStack(spacing: DS.Spacing.xs) {
            ProjectTreeHeaderLabel(
                data: data,
                isExpanded: isExpanded,
                avatarSize: DS.Avatar.md,
                avatarColumnWidth: DS.Avatar.xl,
                avatarSpacing: DS.Spacing.lg
            )
            Spacer(minLength: DS.Spacing.xs)
            if let serverName {
                Text(serverName)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            if data.project.status == .active {
                newThreadButton
                    .padding(.trailing, DS.Spacing.md)
            }
        }
        .textCase(nil)
    }

    /// 「+」：单成员直接开草稿，多成员点开原生成员菜单
    @ViewBuilder
    private var newThreadButton: some View {
        if let bot = ProjectNewThreadMenu.directBot(for: members) {
            Button { onNewThread(bot) } label: {
                Image(systemName: "plus")
                    .font(.system(size: Self.plusIconSize, weight: .medium))
                    .foregroundStyle(.primary)
                    .frame(width: Self.accessoryHitWidth, height: Self.accessoryHitSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L("新建会话", "New Session"))
        } else {
            NativeMenuButton(
                icon: .systemImage("plus"),
                iconSize: Self.plusIconSize,
                hitSize: Self.accessoryHitWidth,
                accessibilityLabel: L("新建会话", "New Session"),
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

extension BotListRowMetrics {
    /// 项目会话子行内边距（沿用原项目主页会话行的舒展节奏）
    static let projectThreadRowInsets = EdgeInsets(
        top: DS.Spacing.xl,
        leading: rowHorizontalInset,
        bottom: DS.Spacing.xl,
        trailing: rowHorizontalInset
    )
}
