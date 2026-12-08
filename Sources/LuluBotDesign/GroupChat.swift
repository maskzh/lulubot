import LuluBotCore
import SwiftUI

// 群聊的头像、顶部胶囊、成员发言气泡与「正在输入」（Mac 与 iOS 共用）

/// 群头像：最多 4 位成员拼成圆形宫格（2 人左右对半错位、3 人一大两小、4 人田字格），成员之间用底色细缝分开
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
        let shown = Array(members.prefix(Self.maxShown))
        return Group {
            if shown.count <= 1 {
                if let bot = shown.first {
                    BotAvatar(bot: bot, size: size)
                } else {
                    Circle().fill(.quaternary)
                }
            } else if let layout = Self.layouts[shown.count] {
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


/// 群聊里成员正在回应：头像 + 三个依次跳动圆点的气泡（类 iMessage），动画交给 Core Animation
public struct GroupTypingRow: View {
    let bot: Bot

    public init(bot: Bot) {
        self.bot = bot
    }

    private static var avatarSize: CGFloat { GroupBubbleStyle.avatarSize }
    /// 一次完整呼吸的时长（秒）
    private static let period: TimeInterval = 1.2
    /// 相邻圆点的相位差（秒）
    private static let phaseStep: TimeInterval = 0.2

    public var body: some View {
        HStack(alignment: .bottom, spacing: GroupBubbleStyle.avatarSpacing) {
            BotAvatar(bot: bot, size: Self.avatarSize)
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
            .padding(.horizontal, DS.Bubble.horizontalPadding)
                .padding(.vertical, DS.Bubble.verticalPadding)
            .background(GroupBubbleStyle.fill, in: Capsule())
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L("\(bot.name) 正在回应", "\(bot.name) is responding"))
        .help(L("\(bot.name) 正在回应", "\(bot.name) is responding"))
    }
}


/// 群聊成员发言气泡（类 iMessage 群聊）：左侧头像贴底，上方名字，正文整条放进气泡；与「正在输入」气泡同一底色
public struct GroupReplyBubble<Content: View>: View {
    let bot: Bot
    @ViewBuilder let content: Content

    public init(bot: Bot, @ViewBuilder content: () -> Content) {
        self.bot = bot
        self.content = content()
    }


    public var body: some View {
        HStack(alignment: .bottom, spacing: GroupBubbleStyle.avatarSpacing) {
            BotAvatar(bot: bot, size: GroupBubbleStyle.avatarSize)
            VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                Text(bot.name)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.leading, DS.Spacing.sm)
                VStack(alignment: .leading, spacing: DS.Spacing.md) {
                    content
                }
                .padding(.horizontal, DS.Bubble.horizontalPadding)
                .padding(.vertical, DS.Bubble.verticalPadding)
                .background(GroupBubbleStyle.fill, in: RoundedRectangle(cornerRadius: DS.Radius.bubble, style: .continuous))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 群聊气泡（发言、正在输入）共用的底色
public enum GroupBubbleStyle {
    /// 气泡底色
    public static let fill = AnyShapeStyle(.quaternary.opacity(0.6))
    /// 头像直径
    public static let avatarSize: CGFloat = DS.Avatar.lg
    /// 头像与气泡的间距
    public static let avatarSpacing: CGFloat = DS.Spacing.sm
    /// 气泡（及其下方操作栏）相对行首的缩进：头像 + 间距
    public static let contentIndent: CGFloat = avatarSize + avatarSpacing
}

/// 群发言里「@Bot 名」的高亮：主题色文字 + 浅主题色底，与输入框里的 Bot 标签同一套颜色
public enum MentionHighlight {
    /// 高亮底色的不透明度
    private static let backgroundOpacity = 0.14

    public static func apply(_ blocks: [MarkdownBlock], names: [String]) -> [MarkdownBlock] {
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


/// 群成员发言气泡里的内容（Mac 与 iOS 共用）：Markdown 正文（高亮 @ 的成员名），没有正文块时显示纯文本；附件区由各端提供
public struct GroupReplyContent<Attachments: View>: View {
    let blocks: [MarkdownBlock]
    let fallbackText: String
    let mentionNames: [String]
    let imagePixelSizes: [String: CGSize]
    let chatFontSize: ChatFontSize
    let attachments: Attachments

    public init(
        blocks: [MarkdownBlock],
        fallbackText: String,
        mentionNames: [String],
        imagePixelSizes: [String: CGSize],
        chatFontSize: ChatFontSize,
        @ViewBuilder attachments: () -> Attachments
    ) {
        self.blocks = blocks
        self.fallbackText = fallbackText
        self.mentionNames = mentionNames
        self.imagePixelSizes = imagePixelSizes
        self.chatFontSize = chatFontSize
        self.attachments = attachments()
    }

    public var body: some View {
        if blocks.isEmpty {
            Text(fallbackText)
                .font(.system(size: chatFontSize.bodyPointSize))
                .lineSpacing(DS.Typography.lineSpacing)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            VStack(alignment: .leading, spacing: MarkdownView.blockSpacing) {
                ForEach(Array(MentionHighlight.apply(blocks, names: mentionNames).enumerated()), id: \.offset) { _, block in
                    MarkdownBlockView(block: block, imagePixelSizes: imagePixelSizes, chatFontSize: chatFontSize)
                        .equatable()
                }
            }
        }
        attachments
    }
}
