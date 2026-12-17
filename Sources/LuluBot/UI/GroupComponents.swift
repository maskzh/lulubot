import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

// MARK: - 群头像

/// 侧栏中的群条目：与 Bot 条目同尺寸、同样的选中外环、悬停底与状态/未读徽标位置；工作中优先于未读数字
struct SidebarGroupItem: View {
    let members: [Bot]
    let isBusy: Bool
    let unreadCount: Int
    let isSelected: Bool
    var serverIcon: ServerIcon? = nil
    var serverTitle: String? = nil

    private var size: CGFloat { BotRail.avatarSize }

    var body: some View {
        GroupAvatar(members: members, size: size)
            .padding(SidebarBotItem.ringInset)
            .overlay {
                if isSelected {
                    Circle().strokeBorder(BrandTheme.accent, lineWidth: DS.Stroke.selectionRing)
                }
            }
            // 徽标绘制在选中环之上（连同选中环一起镂空），与 Bot 条目同一位置
            .botStatusBadge(
                state: isBusy ? .working : .idle,
                avatarSize: size,
                unreadCount: unreadCount,
                inset: SidebarBotItem.ringInset
            )
            .overlay(alignment: .bottomLeading) {
                if let serverIcon {
                    ServerCornerBadge(icon: serverIcon, title: serverTitle, inset: SidebarBotItem.ringInset)
                }
            }
            .contentShape(Circle())
            .hoverRow(in: Circle(), isSelected: isSelected)
    }
}

// MARK: - 顶栏胶囊与群信息

/// 群信息向下弹出框：点击顶部群胶囊展开，改群名、查看成员状态、移出成员
struct GroupInfoPopover: View {
    let groupId: String
    let connection: MacConnection
    @Bindable var state: AppState

    @State private var nameInput = ""
    @FocusState private var isNameFocused: Bool

    private static let avatarSize: CGFloat = 46
    private static let memberAvatarSize: CGFloat = 28

    private var mirror: EngineMirror { connection.session.mirror }

    private var group: BotGroup? {
        mirror.groups.first { $0.id == groupId }
    }

    var body: some View {
        Group {
            if let group {
                content(for: group)
            } else {
                Text(L("群聊已不存在", "Group not found"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(DS.Spacing.xl)
            }
        }
        .frame(width: 308)
        .onAppear { nameInput = group?.name ?? "" }
        .onDisappear(perform: saveName)
    }

    private func content(for group: BotGroup) -> some View {
        let members = mirror.members(of: group)
        let busy = Set(mirror.busyMembers(of: group).map(\.bot.id))
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: DS.Spacing.xl) {
                GroupAvatar(members: members, size: Self.avatarSize)
                VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                    TextField(L("群名", "Group Name"), text: $nameInput)
                        .textFieldStyle(.plain)
                        .font(.headline)
                        .focused($isNameFocused)
                        .onSubmit(saveName)
                    Text(L("\(members.count) 位成员", "\(members.count) members"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                // 超长群名在输入框内横向滚动，不把弹窗撑出边界
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            }

            VStack(spacing: DS.Spacing.xxs) {
                ForEach(members) { bot in
                    HStack(spacing: DS.Spacing.md) {
                        BotAvatar(bot: bot, size: Self.memberAvatarSize, status: mirror.status(of: bot).state)
                        VStack(alignment: .leading, spacing: 0) {
                            Text(bot.name)
                                .font(.callout)
                                .lineLimit(1)
                            Text(busy.contains(bot.id) ? L("正在回应", "Responding") : (bot.summary ?? mirror.agent(for: bot)?.name ?? ""))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: DS.Spacing.md)
                        if group.memberIds.count > BotGroup.minMembers {
                            Button {
                                state.removeMember(bot, from: group, on: connection)
                            } label: {
                                Image(systemName: "minus.circle")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help(L("移出群聊", "Remove from Group"))
                        }
                    }
                    .padding(.horizontal, DS.Spacing.md)
                    .padding(.vertical, DS.Spacing.xs)
                    .hoverNeutralRow(in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
                }
            }

            Text(L("在群里 @ 其他 Bot 就能拉它进群（最多 \(BotGroup.maxMembers) 位）。", "@ another Bot in the group to invite it (up to \(BotGroup.maxMembers))."))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(DS.Spacing.xl)
    }

    private func saveName() {
        guard let group else { return }
        let trimmed = nameInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != group.name else { return }
        state.renameGroup(group, to: trimmed, on: connection)
    }
}

// MARK: - 正在输入

// MARK: - 新建群聊

/// 新建群聊：顶部群头像实时预览 + 群名（留空用成员名），下方整行可点的成员列表（右侧勾选圆），选 2–6 个
struct NewGroupSheet: View {
    let bots: [Bot]
    let onCreate: (GroupDraft) -> Void
    let onCancel: () -> Void

    @State private var draft = GroupDraft()

    /// 弹窗宽度
    private static let sheetWidth: CGFloat = 400
    /// 成员列表最大高度（超出滚动）
    private static let listMaxHeight: CGFloat = 320
    /// 顶部群头像预览直径
    private static let previewSize: CGFloat = 56
    /// 成员行头像直径
    private static let rowAvatarSize: CGFloat = 30
    /// 勾选圆直径
    private static let checkSize: CGFloat = 20
    /// 禁用态成员行不透明度
    private static let disabledRowOpacity: Double = 0.45

    private var selectedBots: [Bot] {
        draft.memberIds.compactMap { id in bots.first { $0.id == id } }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.xl) {
            HStack(spacing: DS.Spacing.xl) {
                GroupAvatar(members: selectedBots, size: Self.previewSize)
                    .animation(DS.Motion.quick, value: draft.memberIds)
                VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                    Text(L("新建群聊", "New Group"))
                        .font(.headline)
                    TextField(draft.namePlaceholder(bots: bots), text: $draft.name)
                    .textFieldStyle(.roundedBorder)
                }
            }

            VStack(alignment: .leading, spacing: DS.Spacing.sm) {
                HStack {
                    Text(L("成员", "Members"))
                        .font(DS.Typography.sectionHeader)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(L("已选 \(draft.memberIds.count) 个，最多 \(BotGroup.maxMembers) 个", "\(draft.memberIds.count) selected, up to \(BotGroup.maxMembers)"))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, DS.Spacing.xs)

                ScrollView {
                    VStack(spacing: DS.Spacing.xxs) {
                        ForEach(bots) { memberRow($0) }
                    }
                    .padding(DS.Spacing.xs)
                }
                .frame(maxHeight: Self.listMaxHeight)
                .fixedSize(horizontal: false, vertical: true)
                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous))
            }

            HStack {
                Spacer()
                Button(L("取消", "Cancel"), action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button(L("创建", "Create")) {
                    onCreate(draft)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!draft.isValid)
            }
        }
        .padding(DS.Spacing.xxl)
        .frame(width: Self.sheetWidth)
    }

    private func memberRow(_ bot: Bot) -> some View {
        let disabledReason = GroupDraft.disabledReason(for: bot)
        let isSelected = draft.isSelected(bot.id)
        let isDisabled = !draft.canToggle(bot)
        return Button {
            withAnimation(DS.Motion.quick) {
                draft.toggle(bot)
            }
        } label: {
            HStack(spacing: DS.Spacing.md) {
                BotAvatar(bot: bot, size: Self.rowAvatarSize)
                VStack(alignment: .leading, spacing: 0) {
                    Text(bot.name)
                        .font(.body)
                        .foregroundStyle(disabledReason == nil ? .primary : .secondary)
                        .lineLimit(1)
                    if let disabledReason {
                        Text(disabledReason)
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    } else if let summary = bot.summary, !summary.isEmpty {
                        Text(summary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: DS.Spacing.md)
                if disabledReason != nil {
                    Image(systemName: "lock.fill")
                        .font(.subheadline)
                        .foregroundStyle(.tertiary)
                } else {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: Self.checkSize))
                        .foregroundStyle(isSelected ? AnyShapeStyle(BrandTheme.accent) : AnyShapeStyle(.tertiary))
                        .contentTransition(.symbolEffect(.replace))
                }
            }
            .padding(.horizontal, DS.Spacing.md)
            .padding(.vertical, DS.Spacing.sm)
            .contentShape(Rectangle())
            .hoverRow(in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled ? Self.disabledRowOpacity : 1)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
