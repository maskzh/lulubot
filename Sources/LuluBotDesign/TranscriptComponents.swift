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

/// 对话内的时间分隔行（上下留白由行间距给出）
public struct TranscriptTimeSeparator: View {
    let date: Date

    public init(date: Date) {
        self.date = date
    }

    public var body: some View {
        Text(ChatTimeFormat.separator(date))
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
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
                    BotAvatar(bot: sender, size: Self.avatarSize)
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
        .textDetailPopover(isPresented: $isDetailPresented, text: text, rendersMarkdown: true) {
            if let sender {
                BotAvatar(bot: sender, size: Self.detailAvatarSize)
            }
            Text(senderName)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
            Text(verb)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .nativeContextActions {
            MenuModel(elements: [
                .action(title: L("拷贝", "Copy"), icon: .systemImage("doc.on.doc")) { copyToPasteboard(text) }
            ])
        }
    }
}

/// 异步子代理汇报触发的居中单行胶囊（终端图标 + 清爽状态文案，与跨 Bot 协作胶囊区分），点按在浮层中查看完整 Markdown 汇报
public struct SubagentMessagePill: View {
    let text: String

    @State private var isDetailPresented = false

    public init(text: String) {
        self.text = text
    }

    public var body: some View {
        let presentation = SubagentWakePresentation.parse(text)
        Button { isDetailPresented.toggle() } label: {
            HStack(alignment: .firstTextBaseline, spacing: DS.Spacing.xs) {
                Image(systemName: SubagentWakePresentation.symbolName)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.secondary)
                if presentation.pillSummary.isEmpty {
                    Text(presentation.detailTitle)
                        .fontWeight(.medium)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                } else {
                    Text("\(Text(presentation.pillLabel).fontWeight(.medium).foregroundStyle(.primary))\(Text(presentation.separator).foregroundStyle(.secondary))\(Text(presentation.pillSummary).foregroundStyle(.secondary))")
                        .lineLimit(1)
                }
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
        .textDetailPopover(isPresented: $isDetailPresented, text: text, rendersMarkdown: true) {
            Image(systemName: SubagentWakePresentation.symbolName)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(presentation.detailTitle)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
            if let subtitle = presentation.detailSubtitle {
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .nativeContextActions {
            MenuModel(elements: [
                .action(title: L("拷贝", "Copy"), icon: .systemImage("doc.on.doc")) { copyToPasteboard(text) }
            ])
        }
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
    /// 点击热区上下外扩（不占布局）：标签不再靠最小高度撑高，热区仍覆盖到下方正文前的留白
    static let hitOutset: CGFloat = DS.TranscriptGap.block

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
            .padding(.leading, DS.Spacing.xs)
            .padding(.trailing, DS.Spacing.lg)
            .contentShape(Rectangle().inset(by: -Self.hitOutset))
        }
        .buttonStyle(.plain)
        .hoverTextButton()
        .padding(.leading, -DS.Spacing.xs)
        .help(L("定位到原消息", "Jump to original message"))
        .accessibilityElement(children: .combine)
        .accessibilityHint(L("定位到原消息", "Jump to original message"))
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
        HStack(spacing: DS.Spacing.sm) {
            // 图标与文案按基线对齐；重试按钮独立居中，避免其固定热区参与基线计算把整行撑高
            HStack(alignment: .firstTextBaseline, spacing: DS.Spacing.sm) {
                Image(systemName: failed ? "exclamationmark.circle" : "stop.circle")
                    .foregroundStyle(failed ? AnyShapeStyle(.red) : AnyShapeStyle(.tertiary))
                let message = failed ? (task.errorMessage ?? L("投递失败", "Delivery failed")) : L("已停止", "Stopped")
                // 状态行固定一行：过长时先缩小字号，仍放不下再截断，悬停可看全文
                Text(message)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(Self.minimumTextScale)
                    .help(message)
                    .textSelection(.enabled)
            }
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

/// 回复下方的操作栏：拷贝、引用、查看过程与完成时间（Mac 悬停显示；iOS 不显示，改为长按菜单）
public struct ReplyActionBar: View {
    let text: String
    let date: Date
    /// 有过程步骤时才显示「查看过程」按钮
    let process: ReplyProcessInfo?
    let onQuote: () -> Void
    @State private var isProcessPresented = false

    public init(
        text: String,
        date: Date,
        process: ReplyProcessInfo? = nil,
        onQuote: @escaping () -> Void
    ) {
        self.text = text
        self.date = date
        self.process = process
        self.onQuote = onQuote
    }

    private static let iconBoxSize = DS.Control.replyActionSize

    public var body: some View {
        HStack(spacing: DS.Spacing.xs) {
            CopyIconButton(text: text, size: Self.iconBoxSize)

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

            if let process {
                Button { isProcessPresented = true } label: {
                    Image(systemName: ReplyProcessInfo.symbolName)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(width: Self.iconBoxSize, height: Self.iconBoxSize)
                        .contentShape(Circle())
                }
                .hoverIconButton()
                .accessibilityLabel(L("查看过程", "Show process"))
                .help(L("查看过程", "Show process"))
                .transcriptDetail(
                    isPresented: $isProcessPresented,
                    width: DS.Layout.popoverWidth,
                    maxHeight: DS.Layout.popoverMaxHeight
                ) {
                    TaskProcessDetail(title: process.summary, steps: process.steps)
                }
            }

            Text(date.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(L10n.locale)))
                .font(.subheadline)
                .foregroundStyle(.tertiary)
                .padding(.leading, DS.Spacing.xs)
        }
        .buttonStyle(.plain)
    }
}

/// 消息流顶部「加载更早的 N 条消息」胶囊按钮（Mac 与 iOS 共用）
public struct LoadEarlierButton: View {
    let hiddenCount: Int
    /// 正在向 server 请求更早一页：显示转圈并禁用，避免重复点击
    let isLoading: Bool
    let action: () -> Void

    public init(hiddenCount: Int, isLoading: Bool = false, action: @escaping () -> Void) {
        self.hiddenCount = hiddenCount
        self.isLoading = isLoading
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            HStack(spacing: DS.Spacing.sm) {
                if isLoading {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.footnote.weight(.medium))
                }
                Text(title)
                    .font(.footnote.weight(.medium))
            }
            .foregroundStyle(Color.secondary)
            .padding(.horizontal, DS.Spacing.lg)
            .padding(.vertical, DS.Spacing.sm)
            .background(.fill.tertiary, in: Capsule())
            .hoverRow(in: Capsule())
        }
        .buttonStyle(.plain)
        .tint(.primary)
        .frame(maxWidth: .infinity)
        .padding(.bottom, DS.Spacing.xl)
        .disabled(isLoading)
    }

    /// 本地还有未展开的历史时给出条数；服务端分页时条数未知，用通用文案
    private var title: String {
        hiddenCount > 0
            ? L("加载更早的 \(hiddenCount) 条消息", "Load \(hiddenCount) earlier messages")
            : L("加载更早的消息", "Load earlier messages")
    }
}
