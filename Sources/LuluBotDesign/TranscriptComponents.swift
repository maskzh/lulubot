#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif
import LuluBotCore
import SwiftUI

// 对话流里的行组件（Mac 与 iOS 共用同一份实现）

/// 聊天中的时间显示规则（对齐「信息」App）
public enum ChatTimeFormat {
    /// 对话内时间分隔：「今天 14:32」/「Today 2:32 PM」
    public static func separator(_ date: Date) -> String {
        let calendar = Calendar.current
        let locale = L10n.locale
        let time = date.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(locale))
        if calendar.isDateInToday(date) { return L("今天 \(time)", "Today \(time)") }
        if calendar.isDateInYesterday(date) { return L("昨天 \(time)", "Yesterday \(time)") }
        return date.formatted(Date.FormatStyle().month().day().weekday(.wide).hour().minute().locale(locale))
    }

    /// 会话列表右上角的最近时间：今天显示时刻，昨天显示「昨天」，一周内显示星期，更早显示日期
    public static func listStamp(_ date: Date, now: Date = Date()) -> String {
        let calendar = Calendar.current
        let locale = L10n.locale
        if calendar.isDateInToday(date) {
            return date.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(locale))
        }
        if calendar.isDateInYesterday(date) { return L("昨天", "Yesterday") }
        if let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day, days < 7 {
            return date.formatted(Date.FormatStyle().weekday(.wide).locale(locale))
        }
        return date.formatted(Date.FormatStyle(date: .numeric, time: .omitted).locale(locale))
    }
}

/// 对话内的时间分隔行
public struct TranscriptTimeSeparator: View {
    let date: Date
    let isFirst: Bool

    public init(date: Date, isFirst: Bool) {
        self.date = date
        self.isFirst = isFirst
    }

    public var body: some View {
        Text(ChatTimeFormat.separator(date))
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.top, isFirst ? DS.Spacing.xs : DS.Spacing.md)
            .padding(.bottom, DS.Spacing.xl)
    }
}

/// 其他 Bot 发来的请求 / 转交回来的回复：居中的单行胶囊（发送方头像、名字、请求或回复），点按在浮层中查看全文（不改变布局）
public struct BotMessagePill: View {
    let sender: Bot?
    let isReply: Bool
    let text: String

    @State private var isDetailPresented = false

    public init(sender: Bot?, isReply: Bool, text: String) {
        self.sender = sender
        self.isReply = isReply
        self.text = text
    }

    /// 胶囊内发送方头像直径
    private static let avatarSize: CGFloat = DS.Avatar.xs
    /// 浮层内发送方头像直径
    private static let detailAvatarSize: CGFloat = DS.Avatar.sm
    /// 胶囊正文（.subheadline）的大写字母高度，用于头像与文字垂直居中
    #if canImport(AppKit)
    private static let textCapHeight = NSFont.preferredFont(forTextStyle: .subheadline).capHeight
    #else
    private static let textCapHeight = UIFont.preferredFont(forTextStyle: .subheadline).capHeight
    #endif

    private var senderName: String { sender?.name ?? L("已删除的 Bot", "Deleted Bot") }
    private var verb: String { isReply ? L("回复", "replied") : L("请求", "requested") }

    public var body: some View {
        let capHeight = Self.textCapHeight
        Button { isDetailPresented.toggle() } label: {
            HStack(alignment: .firstTextBaseline, spacing: DS.Spacing.xs) {
                if let sender {
                    BotAvatar(bot: sender, size: Self.avatarSize, overflows: false)
                        .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + capHeight / 2 }
                }
                Text("\(Text(senderName).fontWeight(.medium).foregroundStyle(.primary))\(Text(" \(verb)" + L("：", ": ")).foregroundStyle(.secondary))\(Text(text).foregroundStyle(.secondary))")
                    .lineLimit(1)
            }
            .font(.subheadline)
            .padding(.horizontal, DS.Spacing.lg)
            .padding(.vertical, DS.Spacing.xs)
            .background(.fill.tertiary, in: Capsule())
            .hoverRow(in: Capsule())
            .frame(maxWidth: DS.Layout.capsuleMaxWidth)
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity)
        .help(L("查看全文", "Show full message"))
        .popover(isPresented: $isDetailPresented, arrowEdge: .bottom) {
            detail.presentationCompactAdaptation(.popover)
        }
        .contextMenu {
            Button(L("复制", "Copy"), systemImage: "doc.on.doc") { copyToPasteboard(text) }
        }
    }

    private var detail: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.md) {
            HStack(spacing: DS.Spacing.sm) {
                if let sender {
                    BotAvatar(bot: sender, size: Self.detailAvatarSize, overflows: false)
                }
                Text(senderName).font(.headline)
                Text(verb).font(.subheadline).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button { copyToPasteboard(text) } label: {
                    Image(systemName: "doc.on.doc")
                }
                .buttonStyle(.borderless)
                .focusable(false)
                .help(L("复制", "Copy"))
            }
            ScrollView {
                Text(text)
                    .font(.body)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: DS.Layout.popoverMaxHeight)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(DS.Spacing.lg)
        .frame(width: DS.Layout.popoverWidth)
    }
}

/// 主动推送 / 定时任务回复的顶部来源标签行
public struct ProactiveMessageHeader: View {
    let label: String?

    public init(label: String?) {
        self.label = label
    }

    /// 识别定时 / 轮询类主动推送的关键词（统一转小写匹配）
    private static let scheduleKeywords = [
        "定时", "周期", "轮询", "早报", "日报", "周报", "提醒",
        "cron", "schedule", "timer", "poll", "digest", "daily", "weekly"
    ]

    private var displayTitle: String {
        DispatchTask.localizedProactiveLabel(label)
    }

    public static func symbol(for label: String?) -> String {
        guard let label, !label.isEmpty else { return "bell.badge" }
        let lowered = label.lowercased()
        return scheduleKeywords.contains(where: { lowered.contains($0) }) ? "clock" : "bell.badge"
    }

    public var body: some View {
        HStack(spacing: DS.Spacing.xs) {
            Image(systemName: Self.symbol(for: label))
                .font(.caption2.weight(.semibold))
                .foregroundStyle(BrandTheme.accent.opacity(DS.Proactive.headerIconOpacity))
            Text(displayTitle)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, DS.Proactive.badgeHorizontalPadding)
        .padding(.vertical, DS.Proactive.badgeVerticalPadding)
        .background(BrandTheme.subtleTintFill, in: Capsule())
        .accessibilityElement(children: .combine)
    }
}

/// 回复顶部的原消息引用（回复与原消息之间插入了别的消息时显示），点按定位到原消息
public struct ReplyQuoteLabel: View {
    let quote: String
    let onTap: () -> Void

    public init(quote: String, onTap: @escaping () -> Void) {
        self.quote = quote
        self.onTap = onTap
    }

    public var body: some View {
        Button(action: onTap) {
            HStack(spacing: DS.Spacing.xs) {
                Image(systemName: "arrowshape.turn.up.left")
                    .font(.caption2)
                Text(L("回复「\(quote)」", "Re: \"\(quote)\""))
                    .font(.subheadline)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverTextButton()
        .help(L("定位到原消息", "Jump to original message"))
        .accessibilityElement(children: .combine)
        .accessibilityHint(L("定位到原消息", "Jump to original message"))
    }
}

/// 回复顶部的「过程」折叠
public struct TaskProcessDisclosure: View {
    let steps: [TaskStep]
    let startedAt: Date
    let finishedAt: Date
    let isExpanded: Bool
    let onToggle: () -> Void

    public init(steps: [TaskStep], startedAt: Date, finishedAt: Date, isExpanded: Bool, onToggle: @escaping () -> Void) {
        self.steps = steps
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.isExpanded = isExpanded
        self.onToggle = onToggle
    }

    /// 折叠箭头占位宽度，展开后的竖线对齐到箭头中心
    private static let chevronWidth: CGFloat = DS.Spacing.lg
    /// 步骤列表左侧竖线宽度
    private static let ruleWidth: CGFloat = 1

    public var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            Button(action: onToggle) {
                HStack(spacing: DS.Spacing.sm) {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .frame(width: Self.chevronWidth)
                    Text(L(
                        "过程 · \(steps.count) 步 · 用时 \(Self.duration(finishedAt.timeIntervalSince(startedAt)))",
                        "Process · \(steps.count) steps · \(Self.duration(finishedAt.timeIntervalSince(startedAt)))"
                    ))
                    .font(.subheadline)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverTextButton()
            .accessibilityHint(isExpanded ? L("收起过程", "Collapse process") : L("展开过程", "Expand process"))

            if isExpanded {
                VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                    ForEach(Array(steps.enumerated()), id: \.offset) { _, step in
                        Text(step.text)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .textSelection(.enabled)
                    }
                }
                .padding(.vertical, DS.Spacing.xxs)
                .padding(.leading, Self.chevronWidth + DS.Spacing.sm)
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(.quaternary)
                        .frame(width: Self.ruleWidth)
                        .padding(.leading, (Self.chevronWidth - Self.ruleWidth) / 2)
                }
            }
        }
    }

    private static func duration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let (m, sec) = (total / 60, total % 60)
        if m == 0 { return L("\(sec) 秒", "\(sec)s") }
        return sec == 0 ? L("\(m) 分", "\(m)m") : L("\(m) 分 \(sec) 秒", "\(m)m \(sec)s")
    }
}

/// 会话上下文重置分割线
public struct ContextResetDivider: View {
    let date: Date

    public init(date: Date) {
        self.date = date
    }

    public var body: some View {
        let timeStr = date.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(L10n.locale))
        HStack(spacing: DS.Spacing.lg) {
            VStack { Divider() }
            HStack(spacing: DS.Spacing.xs) {
                Image(systemName: "plus.bubble")
                    .font(.caption2)
                Text(L("已开启新话题 · \(timeStr)", "New topic · \(timeStr)"))
                    .font(.caption2)
            }
            .foregroundStyle(.tertiary)
            .fixedSize()
            VStack { Divider() }
        }
        .accessibilityElement(children: .combine)
    }
}

/// 系统事件消息（如 A2UI 交互卡片回调）：居中弱化胶囊，不渲染为用户气泡
public struct SystemMessageRow: View {
    let text: String
    let date: Date

    public init(text: String, date: Date) {
        self.text = text
        self.date = date
    }


    public var body: some View {
        let timeStr = date.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(L10n.locale))
        HStack(spacing: DS.Spacing.xs) {
            Image(systemName: "hand.tap")
                .font(.caption2)
            Text(text)
                .font(.caption)
                .lineLimit(2)
                .multilineTextAlignment(.center)
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, DS.Spacing.md)
        .padding(.vertical, DS.Spacing.xs)
        .background(.fill.quaternary, in: Capsule())
        .overlay {
            Capsule()
                .strokeBorder(DS.Stroke.subtleBorder, lineWidth: DS.Stroke.hairline)
        }
        .frame(maxWidth: DS.Layout.capsuleMaxWidth)
        .frame(maxWidth: .infinity)
        .help(timeStr)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(text), \(timeStr)")
    }
}

/// 任务失败 / 已停止的状态行：右对齐紧贴用户消息，重试就在旁边
public struct TaskStatusFooter: View {
    let task: DispatchTask
    let onRetry: () -> Void
    /// 错误文案为保持一行允许缩小到的最小比例
    private static let minimumTextScale: CGFloat = 0.7

    public init(task: DispatchTask, onRetry: @escaping () -> Void) {
        self.task = task
        self.onRetry = onRetry
    }

    public var body: some View {
        let failed = task.status == .failed
        HStack(alignment: .firstTextBaseline, spacing: DS.Spacing.sm) {
            Image(systemName: failed ? "exclamationmark.circle.fill" : "stop.circle")
                .foregroundStyle(failed ? AnyShapeStyle(.red) : AnyShapeStyle(.tertiary))
            let message = failed ? (task.errorMessage ?? L("投递失败", "Delivery failed")) : L("已停止", "Stopped")
            // 状态行固定一行：过长时先缩小字号，仍放不下再截断，悬停可看全文
            Text(message)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(Self.minimumTextScale)
                .help(message)
                .textSelection(.enabled)
            Button(action: onRetry) {
                Image(systemName: "arrow.clockwise")
                    .fontWeight(.medium)
                    .frame(width: DS.Control.smallIconButtonSize, height: DS.Control.smallIconButtonSize)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .hoverIconButton()
            .accessibilityLabel(L("重试", "Retry"))
            .help(L("重新发送", "Resend"))
        }
        .font(.subheadline)
        .accessibilityElement(children: .combine)
    }
}

/// 回复下方的操作栏：拷贝、引用与完成时间（Mac 悬停显示；iOS 不显示，改为长按菜单）
public struct ReplyActionBar: View {
    let text: String
    let date: Date
    /// 群聊回复：与气泡左缘对齐（让开头像）
    let isIndented: Bool
    let onQuote: () -> Void

    public init(text: String, date: Date, isIndented: Bool, onQuote: @escaping () -> Void) {
        self.text = text
        self.date = date
        self.isIndented = isIndented
        self.onQuote = onQuote
    }

    @State private var copied = false
    private static let copiedFeedbackDuration: Duration = .seconds(1.5)
    private static let iconBoxSize = DS.Control.replyActionSize

    public var body: some View {
        HStack(spacing: DS.Spacing.xs) {
            Button {
                copyToPasteboard(text)
                copied = true
                Task {
                    try? await Task.sleep(for: Self.copiedFeedbackDuration)
                    copied = false
                }
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.subheadline.weight(copied ? .semibold : .regular))
                    .foregroundStyle(copied ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
                    .frame(width: Self.iconBoxSize, height: Self.iconBoxSize)
                    .contentShape(Circle())
            }
            .hoverIconButton()
            .help(copied ? L("已拷贝", "Copied") : L("拷贝", "Copy"))

            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button(action: onQuote) {
                    Image(systemName: InlineToken.quoteSymbol)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(width: Self.iconBoxSize, height: Self.iconBoxSize)
                        .contentShape(Circle())
                }
                .hoverIconButton()
                .accessibilityLabel(L("引用", "Quote"))
                .help(L("引用", "Quote"))
            }

            Text(date.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(L10n.locale)))
                .font(.subheadline)
                .foregroundStyle(.tertiary)
                .padding(.leading, DS.Spacing.xs)
        }
        .buttonStyle(.plain)
        .padding(.leading, isIndented ? GroupBubbleStyle.contentIndent : 0)
    }
}

/// 消息流顶部「加载更早的 N 条消息」胶囊按钮（Mac 与 iOS 共用）
public struct LoadEarlierButton: View {
    let hiddenCount: Int
    let action: () -> Void

    public init(hiddenCount: Int, action: @escaping () -> Void) {
        self.hiddenCount = hiddenCount
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            Label(L("加载更早的 \(hiddenCount) 条消息", "Load \(hiddenCount) earlier messages"), systemImage: "clock.arrow.circlepath")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .padding(.horizontal, DS.Spacing.xl)
                .padding(.vertical, DS.Spacing.xs)
                .background(.fill.tertiary, in: Capsule())
        }
        .buttonStyle(.plain)
        .hoverRow(in: Capsule())
        .frame(maxWidth: .infinity)
        .padding(.bottom, DS.Spacing.xl)
    }
}
