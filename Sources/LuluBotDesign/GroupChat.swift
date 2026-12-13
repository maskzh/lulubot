import LuluBotCore
import SwiftUI

// 群聊的头像、顶部胶囊、成员发言气泡与「正在输入」（Mac 与 iOS 共用）

/// 群头像：全部成员（最多 6 位）拼成圆形拼图（布局见 `GroupAvatarLayout`），成员之间用底色细缝分开
/// 传入 isBusy 或 unreadCount 时右下角带状态徽标（工作中优先于未读数字胶囊），与 Bot 头像同一套
public struct GroupAvatar: View {
    let members: [Bot]
    let size: CGFloat
    var isBusy: Bool?
    var unreadCount: Int = 0

    public init(members: [Bot], size: CGFloat, isBusy: Bool? = nil, unreadCount: Int = 0) {
        self.members = members
        self.size = size
        self.isBusy = isBusy
        self.unreadCount = unreadCount
    }

    /// 成员头像之间分隔描边宽度占群头像的比例
    private static let gapRatio: CGFloat = 0.03

    public var body: some View {
        if let isBusy {
            grid.botStatusBadge(state: isBusy ? .working : .idle, avatarSize: size, unreadCount: unreadCount)
        } else if unreadCount > 0 {
            grid.botStatusBadge(state: .idle, avatarSize: size, unreadCount: unreadCount)
        } else {
            grid
        }
    }

    private var grid: some View {
        let shown = Array(members.prefix(BotGroup.maxMembers))
        return Group {
            if shown.count <= 1 {
                if let bot = shown.first {
                    BotAvatar(bot: bot, size: size)
                } else {
                    Circle().fill(.quaternary)
                }
            } else if let layout = GroupAvatarLayout.layout(memberCount: shown.count) {
                let memberSize = size * layout.diameter
                ZStack {
                    Circle().fill(.quaternary)
                    ForEach(Array(shown.enumerated()), id: \.element.id) { index, bot in
                        // 分隔细缝垫在成员头像下面，鹿鹿的鹿角照常盖在上面，与单独头像一致
                        BotAvatar(bot: bot, size: memberSize)
                            .background { Circle().fill(.background).padding(-max(1, size * Self.gapRatio)) }
                            .offset(x: layout.offsets[index].x * size, y: layout.offsets[index].y * size)
                    }
                }
            }
        }
        .frame(width: size, height: size)
        .accessibilityLabel(members.map(\.name).joined(separator: "、"))
    }
}


/// 工具栏居中的当前群胶囊内容：群头像 + 群名 + 成员数（有成员在处理时显示处理中人数）
public struct GroupSessionHeader: View {
    let group: BotGroup
    let members: [Bot]
    let busyCount: Int

    public init(group: BotGroup, members: [Bot], busyCount: Int) {
        self.group = group
        self.members = members
        self.busyCount = busyCount
    }

    private static let avatarSize: CGFloat = DS.Avatar.md

    public var body: some View {
        HStack(spacing: DS.Spacing.md) {
            GroupAvatar(members: members, size: Self.avatarSize, isBusy: busyCount > 0)
            Text(group.name)
                .font(.body.weight(.semibold))
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: DS.Control.sessionHeaderTitleMaxWidth)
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


/// 群聊成员发言的发言头：小头像 + 名字，右侧可接附加内容（如「正在回应」的跳动圆点）
public struct GroupSpeakerHeader<Trailing: View>: View {
    let bot: Bot
    let trailing: Trailing

    public init(bot: Bot, @ViewBuilder trailing: () -> Trailing) {
        self.bot = bot
        self.trailing = trailing()
    }

    public var body: some View {
        HStack(spacing: DS.Spacing.md) {
            GroupReplySender(bot: bot)
            trailing
            Spacer(minLength: 0)
        }
    }
}

/// 群聊里成员正在回应：与发言头同一行样式（小头像 + 名字）后跟三个依次跳动的圆点，动画交给 Core Animation
public struct GroupTypingRow: View {
    let bot: Bot

    public init(bot: Bot) {
        self.bot = bot
    }

    /// 一次完整呼吸的时长（秒）
    private static let period: TimeInterval = 1.2
    /// 相邻圆点的相位差（秒）
    private static let phaseStep: TimeInterval = 0.2

    public var body: some View {
        GroupSpeakerHeader(bot: bot) {
            HStack(spacing: DS.Spacing.xs) {
                ForEach(0..<3, id: \.self) { index in
                    BreathingDot(
                        color: .secondary,
                        period: Self.period,
                        minOpacity: 0.3,
                        minScale: 0.7,
                        phaseOffset: Self.period - Double(index) * Self.phaseStep
                    )
                    .frame(width: DS.Bubble.typingDotSize, height: DS.Bubble.typingDotSize)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L("\(bot.name) 正在回应", "\(bot.name) is responding"))
        .help(L("\(bot.name) 正在回应", "\(bot.name) is responding"))
    }
}

/// 群发言里「@Bot 名」的高亮：主题色文字 + 浅主题色底，与输入框里的 Bot 标签同一套颜色。
/// 由原生 Markdown 视图的正文装饰入口调用（库只把代码以外的正文片段交给它）
public enum MentionHighlight {
    /// 高亮底色的不透明度
    private static let backgroundOpacity = 0.14

    public static func decorate(_ text: NSAttributedString, names: [String]) -> NSAttributedString {
        let tokens = names.filter { !$0.isEmpty }.sorted { $0.count > $1.count }.map { "@\($0)" }
        guard !tokens.isEmpty else { return text }
        let string = text.string as NSString
        var marked: [NSRange] = []
        for token in tokens {
            var searchRange = NSRange(location: 0, length: string.length)
            while true {
                let found = string.range(of: token, options: [], range: searchRange)
                guard found.location != NSNotFound else { break }
                searchRange = NSRange(location: NSMaxRange(found), length: string.length - NSMaxRange(found))
                // 长名字优先，已被更长名字覆盖的位置跳过
                if !marked.contains(where: { NSIntersectionRange($0, found).length > 0 }) { marked.append(found) }
            }
        }
        guard !marked.isEmpty else { return text }
        let result = NSMutableAttributedString(attributedString: text)
        let accent = TranscriptPlatformColor(BrandTheme.accent)
        for range in marked {
            result.addAttribute(.foregroundColor, value: accent, range: range)
            result.addAttribute(.backgroundColor, value: accent.withAlphaComponent(backgroundOpacity), range: range)
        }
        return result
    }
}
