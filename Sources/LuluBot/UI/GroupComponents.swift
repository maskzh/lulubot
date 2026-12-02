import LuluBotCore
import SwiftUI

// MARK: - 群头像

/// 群头像：最多 4 位成员拼成圆形宫格（2 人左右对半错位、3 人一大两小、4 人田字格），成员之间用底色细缝分开
struct GroupAvatar: View {
    let members: [Bot]
    let size: CGFloat

    /// 最多显示的成员数
    private static let maxShown = 4
    /// 成员头像之间分隔描边宽度占群头像的比例
    private static let gapRatio: CGFloat = 0.03
    /// 按人数的成员头像直径与各自圆心偏移（均为占群头像的比例）：2 人对角、3 人品字、4 人田字，头像完整不裁切
    private static let layouts: [Int: (diameter: CGFloat, offsets: [CGPoint])] = [
        2: (0.56, [CGPoint(x: -0.16, y: -0.16), CGPoint(x: 0.16, y: 0.16)]),
        3: (0.48, [CGPoint(x: 0, y: -0.2), CGPoint(x: -0.2, y: 0.15), CGPoint(x: 0.2, y: 0.15)]),
        4: (0.44, [CGPoint(x: -0.2, y: -0.2), CGPoint(x: 0.2, y: -0.2), CGPoint(x: -0.2, y: 0.2), CGPoint(x: 0.2, y: 0.2)]),
    ]

    var body: some View {
        let shown = Array(members.prefix(Self.maxShown))
        Group {
            if shown.count <= 1 {
                if let bot = shown.first {
                    BotAvatar(bot: bot, size: size, overflows: false)
                } else {
                    Circle().fill(.quaternary)
                }
            } else if let layout = Self.layouts[shown.count] {
                let memberSize = size * layout.diameter
                ZStack {
                    Circle().fill(.quaternary)
                    ForEach(Array(shown.enumerated()), id: \.element.id) { index, bot in
                        BotAvatar(bot: bot, size: memberSize, overflows: false)
                            .overlay { Circle().strokeBorder(.background, lineWidth: max(1, size * Self.gapRatio)) }
                            .offset(x: layout.offsets[index].x * size, y: layout.offsets[index].y * size)
                    }
                }
            }
        }
        .frame(width: size, height: size)
        .accessibilityLabel(members.map(\.name).joined(separator: "、"))
    }
}

/// 侧栏中的群条目：与 Bot 条目同尺寸、同样的选中外环、悬停底与状态圆点位置；有成员在处理时显示工作中圆点
struct SidebarGroupItem: View {
    let members: [Bot]
    let isBusy: Bool
    let isSelected: Bool

    private var size: CGFloat { BotRail.avatarSize }

    var body: some View {
        GroupAvatar(members: members, size: size)
            .padding(SidebarBotItem.ringInset)
            .overlay {
                if isSelected {
                    Circle().strokeBorder(BrandTheme.accent, lineWidth: DS.Stroke.selectionRing)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                BotStatusBadge(state: isBusy ? .working : .idle, avatarSize: size)
                    .offset(x: -SidebarBotItem.ringInset, y: -SidebarBotItem.ringInset)
            }
            .contentShape(Circle())
            .hoverRow(in: Circle(), isSelected: isSelected)
    }
}

// MARK: - 顶栏胶囊与群信息

/// 工具栏居中的当前群胶囊内容：群头像 + 群名 + 成员数（有成员在处理时显示处理中人数）
struct GroupSessionHeader: View {
    let group: BotGroup
    let members: [Bot]
    let busyCount: Int

    private static let avatarSize: CGFloat = 24

    var body: some View {
        HStack(spacing: DS.Spacing.md) {
            GroupAvatar(members: members, size: Self.avatarSize)
                .overlay(alignment: .bottomTrailing) {
                    BotStatusBadge(state: busyCount > 0 ? .working : .idle, avatarSize: Self.avatarSize)
                }
            Text(group.name)
                .font(.body.weight(.semibold))
                .lineLimit(1)
                .fixedSize()
            Text("\(members.count)")
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.trailing, DS.Spacing.xs)
        .help(helpText)
    }

    private var helpText: String {
        let names = members.map(\.name).joined(separator: "、")
        return busyCount > 0 ? "\(names) · " + L("\(busyCount) 位成员处理中", "\(busyCount) working") : names
    }
}

/// 群信息向下弹出框：点击顶部群胶囊展开，改群名、查看成员状态、移出成员
struct GroupInfoPopover: View {
    let groupId: String
    @Bindable var state: AppState

    @State private var nameInput = ""
    @FocusState private var isNameFocused: Bool

    private static let avatarSize: CGFloat = 46
    private static let memberAvatarSize: CGFloat = 28

    private var group: BotGroup? {
        state.groups.first { $0.id == groupId }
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
        let members = state.members(of: .group(group))
        let busy = Set(state.busyMembers(of: group).map(\.bot.id))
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
            }

            VStack(spacing: DS.Spacing.xxs) {
                ForEach(members) { bot in
                    HStack(spacing: DS.Spacing.md) {
                        BotAvatar(bot: bot, size: Self.memberAvatarSize, overflows: false)
                            .overlay(alignment: .bottomTrailing) {
                                BotStatusBadge(state: state.status(of: bot).state, avatarSize: Self.memberAvatarSize)
                            }
                        VStack(alignment: .leading, spacing: 0) {
                            Text(bot.name)
                                .font(.callout)
                                .lineLimit(1)
                            Text(busy.contains(bot.id) ? L("正在回应", "Responding") : (bot.summary ?? state.agent(for: bot)?.name ?? ""))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: DS.Spacing.md)
                        if group.memberIds.count > BotGroup.minMembers {
                            Button {
                                state.removeMember(bot, from: group)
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
                    .hoverRow(in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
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
        state.renameGroup(group, to: trimmed)
    }
}

// MARK: - 正在输入

/// 群聊里成员正在回应：头像 + 三个依次跳动圆点的气泡（类 iMessage），动画交给 Core Animation
struct GroupTypingRow: View {
    let bot: Bot

    private static var avatarSize: CGFloat { GroupBubbleStyle.avatarSize }
    /// 圆点直径
    private static let dotSize: CGFloat = 7
    /// 一次完整呼吸的时长（秒）
    private static let period: TimeInterval = 1.2
    /// 相邻圆点的相位差（秒）
    private static let phaseStep: TimeInterval = 0.2
    /// 气泡内边距
    private static let bubblePadding = EdgeInsets(top: 10, leading: 14, bottom: 10, trailing: 14)

    var body: some View {
        HStack(alignment: .bottom, spacing: GroupBubbleStyle.avatarSpacing) {
            BotAvatar(bot: bot, size: Self.avatarSize, overflows: false)
                .padding(.leading, -GroupBubbleStyle.avatarPull)
            HStack(spacing: DS.Spacing.xs) {
                ForEach(0..<3, id: \.self) { index in
                    BreathingDot(
                        color: .secondary,
                        period: Self.period,
                        minOpacity: 0.3,
                        minScale: 0.7,
                        phaseOffset: Self.period - Double(index) * Self.phaseStep
                    )
                    .frame(width: Self.dotSize, height: Self.dotSize)
                }
            }
            .padding(Self.bubblePadding)
            .background(GroupBubbleStyle.fill, in: Capsule())
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L("\(bot.name) 正在回应", "\(bot.name) is responding"))
        .help(L("\(bot.name) 正在回应", "\(bot.name) is responding"))
    }
}

// MARK: - 新建群聊

/// 新建群聊：顶部群头像实时预览 + 群名（留空用成员名），下方整行可点的成员列表（右侧勾选圆），选 2–6 个
struct NewGroupSheet: View {
    let bots: [Bot]
    let onCreate: (String, [String]) -> Void
    let onCancel: () -> Void

    @State private var name = ""
    /// 按勾选先后排列（决定群头像与默认群名的顺序）
    @State private var selectedIds: [String] = []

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

    private var selectedBots: [Bot] {
        selectedIds.compactMap { id in bots.first { $0.id == id } }
    }

    private var isValid: Bool {
        (BotGroup.minMembers...BotGroup.maxMembers).contains(selectedIds.count)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.xl) {
            HStack(spacing: DS.Spacing.xl) {
                GroupAvatar(members: selectedBots, size: Self.previewSize)
                    .animation(DS.Motion.quick, value: selectedIds)
                VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                    Text(L("新建群聊", "New Group"))
                        .font(.headline)
                    TextField(
                        selectedBots.isEmpty ? L("群名（可选）", "Group name (optional)") : GroupChat.defaultName(memberIds: selectedIds, bots: bots),
                        text: $name
                    )
                    .textFieldStyle(.roundedBorder)
                }
            }

            VStack(alignment: .leading, spacing: DS.Spacing.sm) {
                HStack {
                    Text(L("成员", "Members"))
                        .font(DS.Typography.sectionHeader)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(L("已选 \(selectedIds.count) 个，最多 \(BotGroup.maxMembers) 个", "\(selectedIds.count) selected, up to \(BotGroup.maxMembers)"))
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
                    onCreate(name, selectedIds)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!isValid)
            }
        }
        .padding(DS.Spacing.xxl)
        .frame(width: Self.sheetWidth)
    }

    private func memberRow(_ bot: Bot) -> some View {
        let isSelected = selectedIds.contains(bot.id)
        let isDisabled = !isSelected && selectedIds.count >= BotGroup.maxMembers
        return Button {
            withAnimation(DS.Motion.quick) {
                if isSelected { selectedIds.removeAll { $0 == bot.id } } else { selectedIds.append(bot.id) }
            }
        } label: {
            HStack(spacing: DS.Spacing.md) {
                BotAvatar(bot: bot, size: Self.rowAvatarSize, overflows: false)
                VStack(alignment: .leading, spacing: 0) {
                    Text(bot.name)
                        .font(.body)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if let summary = bot.summary, !summary.isEmpty {
                        Text(summary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: DS.Spacing.md)
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: Self.checkSize))
                    .foregroundStyle(isSelected ? AnyShapeStyle(BrandTheme.accent) : AnyShapeStyle(.tertiary))
                    .contentTransition(.symbolEffect(.replace))
            }
            .padding(.horizontal, DS.Spacing.md)
            .padding(.vertical, DS.Spacing.sm)
            .contentShape(Rectangle())
            .hoverRow(in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.45 : 1)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// 群聊里成员发言上方的发言人：小头像 + 名字
struct GroupReplySender: View {
    let bot: Bot

    private static let avatarSize: CGFloat = 20

    var body: some View {
        HStack(spacing: DS.Spacing.sm) {
            BotAvatar(bot: bot, size: Self.avatarSize, overflows: false)
            Text(bot.name)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
        }
    }
}

/// 群聊成员发言气泡（类 iMessage 群聊）：左侧头像贴底，上方名字，正文整条放进气泡；与「正在输入」气泡同一底色
struct GroupReplyBubble<Content: View>: View {
    let bot: Bot
    @ViewBuilder let content: Content

    /// 气泡右侧最小留白，与用户气泡的左侧留白对称
    private static var trailingInset: CGFloat { 80 }
    /// 气泡内边距
    private static var bubblePadding: EdgeInsets { EdgeInsets(top: 9, leading: 14, bottom: 9, trailing: 14) }

    var body: some View {
        HStack(alignment: .bottom, spacing: GroupBubbleStyle.avatarSpacing) {
            BotAvatar(bot: bot, size: GroupBubbleStyle.avatarSize, overflows: false)
                .padding(.leading, -GroupBubbleStyle.avatarPull)
            VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                Text(bot.name)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.leading, DS.Spacing.sm)
                VStack(alignment: .leading, spacing: DS.Spacing.md) {
                    content
                }
                .padding(Self.bubblePadding)
                .background(GroupBubbleStyle.fill, in: RoundedRectangle(cornerRadius: DS.Radius.bubble, style: .continuous))
            }
            Spacer(minLength: Self.trailingInset)
        }
    }
}

/// 群聊气泡（发言、正在输入）共用的底色
enum GroupBubbleStyle {
    /// 气泡底色
    static let fill = AnyShapeStyle(.quaternary.opacity(0.6))
    /// 头像直径
    static let avatarSize: CGFloat = 28
    /// 头像与气泡的间距
    static let avatarSpacing: CGFloat = DS.Spacing.sm
    /// 头像向左伸进行首留白的距离（行首留白是给正文对齐的，头像不需要那么大的边距）
    static let avatarPull: CGFloat = DS.Spacing.sm
    /// 气泡（及其下方操作栏）相对行首的缩进：头像 + 间距 - 左伸
    static let contentIndent: CGFloat = avatarSize + avatarSpacing - avatarPull
}

/// 群发言里「@Bot 名」的高亮：主题色文字 + 浅主题色底，与输入框里的 Bot 标签同一套颜色
enum MentionHighlight {
    /// 高亮底色的不透明度
    private static let backgroundOpacity = 0.14

    static func apply(_ blocks: [MarkdownBlock], names: [String]) -> [MarkdownBlock] {
        let tokens = names.filter { !$0.isEmpty }.sorted { $0.count > $1.count }.map { "@\($0)" }
        guard !tokens.isEmpty else { return blocks }
        return blocks.map { highlight($0, tokens: tokens) }
    }

    private static func highlight(_ block: MarkdownBlock, tokens: [String]) -> MarkdownBlock {
        switch block {
        case .paragraph(let text):
            return .paragraph(highlight(text, tokens: tokens))
        case .heading(let level, let text):
            return .heading(level: level, highlight(text, tokens: tokens))
        case .blockQuote(let children):
            return .blockQuote(children.map { highlight($0, tokens: tokens) })
        case .list(let ordered, let start, let items):
            return .list(ordered: ordered, start: start, items: items.map { item in
                MarkdownListItem(checkbox: item.checkbox, blocks: item.blocks.map { highlight($0, tokens: tokens) })
            })
        case .table, .codeBlock, .thematicBreak, .image:
            return block
        }
    }

    private static func highlight(_ text: AttributedString, tokens: [String]) -> AttributedString {
        var result = text
        var marked: [Range<AttributedString.Index>] = []
        for token in tokens {
            var start = result.startIndex
            while let range = result[start...].range(of: token) {
                start = range.upperBound
                // 长名字优先，已被更长名字覆盖的位置跳过
                guard !marked.contains(where: { $0.overlaps(range) }) else { continue }
                marked.append(range)
                result[range].foregroundColor = BrandTheme.accent
                result[range].backgroundColor = BrandTheme.accent.opacity(backgroundOpacity)
            }
        }
        return result
    }
}

