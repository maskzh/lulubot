import LuluBotClient
import LuluBotCore
import SwiftUI
/// 项目成员与话题浮层（共享）：复用 ThreadSwitcherList 按成员分组展示，自带切换、新建、重命名与关闭
public struct ProjectMemberTopicsView: View {
    let mirror: EngineMirror
    let projectId: String
    let currentThreadId: String?
    let isReadOnly: Bool
    let onSelectThread: (String) -> Void
    let onNewTopic: (Bot) -> Void
    let onRename: (BotThread, String) -> Void
    let onClose: (BotThread) -> Void
    public init(
        mirror: EngineMirror, projectId: String, currentThreadId: String?, isReadOnly: Bool,
        onSelectThread: @escaping (String) -> Void, onNewTopic: @escaping (Bot) -> Void,
        onRename: @escaping (BotThread, String) -> Void, onClose: @escaping (BotThread) -> Void
    ) {
        self.mirror = mirror; self.projectId = projectId; self.currentThreadId = currentThreadId
        self.isReadOnly = isReadOnly; self.onSelectThread = onSelectThread; self.onNewTopic = onNewTopic
        self.onRename = onRename; self.onClose = onClose
    }
    public var body: some View {
        ThreadSwitcherList(
            groups: mirror.members(of: projectId).map { member in
                ThreadSwitcherGroup(
                    id: member.id, items: member.threads,
                    emptyText: L("暂无话题", "No topics yet")
                ) { memberHeader(member) }
            },
            currentThreadId: currentThreadId, allowsEditing: !isReadOnly,
            onSelect: { onSelectThread($0.id) }, onRename: onRename, onClose: onClose
        )
    }
    /// 成员头：点头部等同于选该成员的第一个话题（无话题时禁用）；右侧「+」为只读外的新建话题入口
    private func memberHeader(_ member: ProjectMember) -> some View {
        HStack(spacing: DS.Spacing.sm) {
            Button {
                if let first = member.threads.first { onSelectThread(first.thread.id) }
            } label: {
                HStack(spacing: DS.Spacing.sm) {
                    BotAvatar(bot: member.bot, size: DS.Avatar.sm)
                    Text(member.bot.name).font(.subheadline.weight(.semibold)).foregroundStyle(.primary).lineLimit(1)
                    ProjectRoleBadge(role: member.role)
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(member.threads.isEmpty)
            if !isReadOnly {
                Button {
                    onNewTopic(member.bot)
                } label: {
                    Image(systemName: "plus")
                        .foregroundStyle(Color.secondary)
                        .frame(width: DS.Control.smallIconButtonSize, height: DS.Control.smallIconButtonSize)
                        .contentShape(Circle())
                }
                .buttonStyle(.borderless)
                .hoverIconButton()
                #if os(macOS)
                .help(L("为「\(member.bot.name)」新建话题", "New topic for \(member.bot.name)"))
                #endif
                .accessibilityLabel(L("为「\(member.bot.name)」新建话题", "New topic for \(member.bot.name)"))
            }
        }
    }
}
