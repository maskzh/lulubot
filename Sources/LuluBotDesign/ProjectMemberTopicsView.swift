import LuluBotClient
import LuluBotCore
import SwiftUI

/// 项目成员与话题列表（共享浮层内容）：按 Lead / 项目角色 / 受邀长期角色分组展示各自在本项目内的话题，
/// 点话题切换、点成员打开默认话题、成员旁 + 新建项目话题
public struct ProjectMemberTopicsView: View {
    let mirror: EngineMirror
    let project: Project
    let currentThreadId: String?
    let isReadOnly: Bool
    let onSelectThread: (String) -> Void
    let onOpenDefault: (Bot) -> Void
    let onNewTopic: (Bot) -> Void

    public init(
        mirror: EngineMirror,
        project: Project,
        currentThreadId: String?,
        isReadOnly: Bool,
        onSelectThread: @escaping (String) -> Void,
        onOpenDefault: @escaping (Bot) -> Void,
        onNewTopic: @escaping (Bot) -> Void
    ) {
        self.mirror = mirror
        self.project = project
        self.currentThreadId = currentThreadId
        self.isReadOnly = isReadOnly
        self.onSelectThread = onSelectThread
        self.onOpenDefault = onOpenDefault
        self.onNewTopic = onNewTopic
    }

    private var resolvedProject: Project {
        mirror.project(id: project.id) ?? project
    }

    public var body: some View {
        let project = resolvedProject
        let sections = mirror.memberSections(for: project)
        ScrollView {
            VStack(alignment: .leading, spacing: DS.Spacing.xl) {
                ForEach(Array(sections.enumerated()), id: \.element.id) { index, section in
                    if index > 0 { Divider() }
                    memberSection(section, project: project)
                }
                if sections.isEmpty {
                    Text(L("项目暂无成员", "No members in this project"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(DS.Spacing.xxl)
        }
    }

    @ViewBuilder
    private func memberSection(_ section: ProjectMemberSection, project: Project) -> some View {
        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            HStack(spacing: DS.Spacing.sm) {
                Button {
                    onOpenDefault(section.bot)
                } label: {
                    HStack(spacing: DS.Spacing.sm) {
                        BotAvatar(bot: section.bot, size: DS.Avatar.sm)
                        Text(section.bot.name)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        ProjectRoleBadge(role: section.role)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isReadOnly && section.threads.isEmpty)
                .hoverRow(in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))

                Spacer(minLength: DS.Spacing.sm)

                if !isReadOnly {
                    Button {
                        onNewTopic(section.bot)
                    } label: {
                        Image(systemName: "plus")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                            .frame(width: DS.Control.smallIconButtonSize, height: DS.Control.smallIconButtonSize)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .hoverIconButton()
                    .accessibilityLabel(L("为「\(section.bot.name)」新建话题", "New topic for \(section.bot.name)"))
                }
            }

            if section.threads.isEmpty {
                Text(L("暂无话题", "No topics yet"))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .padding(.leading, DS.Avatar.sm + DS.Spacing.sm)
            } else {
                ForEach(section.threads) { item in
                    topicRow(item)
                }
            }
        }
    }

    private func topicRow(_ item: ThreadSwitchItem) -> some View {
        let isCurrent = item.thread.id == currentThreadId
        let shape = RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous)
        return Button {
            onSelectThread(item.thread.id)
        } label: {
            HStack(spacing: DS.Spacing.md) {
                Circle()
                    .fill(item.isBusy ? AnyShapeStyle(BrandTheme.accent) : AnyShapeStyle(Color.secondary))
                    .frame(width: DS.Bubble.typingDotSize, height: DS.Bubble.typingDotSize)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                    Text(item.thread.title)
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if item.thread.isDefault {
                        Text(L("默认话题", "Default Topic"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: DS.Spacing.sm)
                if item.unreadCount > 0 {
                    Text("\(item.unreadCount)")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(BrandTheme.accent)
                }
                if isCurrent {
                    Image(systemName: "checkmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(BrandTheme.accent)
                }
            }
            .padding(.horizontal, DS.Spacing.md)
            .padding(.vertical, DS.Spacing.sm)
            .background(isCurrent ? BrandTheme.selectionTintFill : AnyShapeStyle(Color.clear), in: shape)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .hoverRow(in: shape, isSelected: isCurrent)
    }
}
