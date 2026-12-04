import AppKit
import LuluBotCore
import Observation
import LuluBotDesign
import SwiftUI

/// 跨扁平块共享单条回复的悬停态：鼠标划过同一条回复的任意块时仅叶子 ReplyActionBar 响应，正文块零重算
@MainActor
@Observable
final class ReplyHoverTracker {
    /// 离开块后的极短去抖时长：避免跨行边界时 mouseExited 先于下一行 mouseEntered 触发导致复制按钮闪烁
    private static let exitDebounce: Duration = .milliseconds(80)

    @ObservationIgnored private var activeRowsByReply: [String: Set<String>] = [:]
    @ObservationIgnored private var pendingClearTask: Task<Void, Never>?
    private(set) var hoveredReplyId: String?

    func setHovering(_ hovering: Bool, rowId: String, replyId: String) {
        if hovering {
            pendingClearTask?.cancel()
            pendingClearTask = nil
            activeRowsByReply[replyId, default: []].insert(rowId)
            if hoveredReplyId != replyId { hoveredReplyId = replyId }
        } else {
            activeRowsByReply[replyId]?.remove(rowId)
            if activeRowsByReply[replyId]?.isEmpty == true {
                activeRowsByReply.removeValue(forKey: replyId)
                guard hoveredReplyId == replyId else { return }
                pendingClearTask?.cancel()
                pendingClearTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: Self.exitDebounce)
                    guard !Task.isCancelled, let self else { return }
                    if self.activeRowsByReply[replyId]?.isEmpty ?? true {
                        self.hoveredReplyId = self.activeRowsByReply.keys.first
                    }
                }
            }
        }
    }
}

/// 其他 Bot 发来的请求 / 转交回来的回复：居中的单行胶囊（发送方头像、名字、请求或回复），点按在浮层中查看全文（不改变布局）
struct BotMessagePill: View {
    let sender: Bot?
    let isReply: Bool
    let text: String

    @State private var isDetailPresented = false

    /// 胶囊内发送方头像直径
    private static let avatarSize: CGFloat = 16
    /// 浮层内发送方头像直径
    private static let detailAvatarSize: CGFloat = 22
    /// 胶囊正文（.subheadline）的大写字母高度，用于头像与文字垂直居中
    private static let textCapHeight = NSFont.preferredFont(forTextStyle: .subheadline).capHeight
    /// 胶囊最大宽度，避免长消息铺满整行
    private static let maxWidth: CGFloat = 480
    /// 全文浮层宽度
    private static let detailWidth: CGFloat = 360
    /// 全文浮层正文最大高度，超出滚动
    private static let detailMaxTextHeight: CGFloat = 320

    private var senderName: String { sender?.name ?? L("已删除的 Bot", "Deleted Bot") }
    private var verb: String { isReply ? L("回复", "replied") : L("请求", "requested") }

    var body: some View {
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
            .padding(.vertical, 5)
            .background(.fill.tertiary, in: Capsule())
            .hoverRow(in: Capsule())
            .frame(maxWidth: Self.maxWidth)
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity)
        .help(L("查看全文", "Show full message"))
        .popover(isPresented: $isDetailPresented, arrowEdge: .bottom) { detail }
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
            .frame(maxHeight: Self.detailMaxTextHeight)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(DS.Spacing.lg)
        .frame(width: Self.detailWidth)
    }
}

/// 主动推送 / 定时任务回复的顶部来源标签行
struct ProactiveMessageHeader: View {
    let label: String?

    /// 识别定时 / 轮询类主动推送的关键词（统一转小写匹配）
    private static let scheduleKeywords = [
        "定时", "周期", "轮询", "早报", "日报", "周报", "提醒",
        "cron", "schedule", "timer", "poll", "digest", "daily", "weekly"
    ]

    private var displayTitle: String {
        DispatchTask.localizedProactiveLabel(label)
    }

    private var symbolName: String {
        Self.symbol(for: label)
    }

    static func symbol(for label: String?) -> String {
        guard let label, !label.isEmpty else { return "bell.badge" }
        let lowered = label.lowercased()
        return scheduleKeywords.contains(where: { lowered.contains($0) }) ? "clock" : "bell.badge"
    }

    var body: some View {
        HStack(spacing: DS.Spacing.xs) {
            Image(systemName: symbolName)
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

/// 主动推送消息的左侧品牌色竖条（Callout 风格，跨扁平多行无缝衔接并在首尾形成圆角端帽）
struct ProactiveCalloutModifier: ViewModifier {
    let position: TranscriptDisplayRow.ProactiveBarPosition?

    func body(content: Content) -> some View {
        if let position {
            let topRadius: CGFloat = (position == .first || position == .single) ? DS.Proactive.barCornerRadius : 0
            let bottomRadius: CGFloat = (position == .last || position == .single) ? DS.Proactive.barCornerRadius : 0
            content
                .padding(.leading, DS.Proactive.contentIndent)
                .overlay(alignment: .leading) {
                    UnevenRoundedRectangle(
                        topLeadingRadius: topRadius,
                        bottomLeadingRadius: bottomRadius,
                        bottomTrailingRadius: bottomRadius,
                        topTrailingRadius: topRadius,
                        style: .continuous
                    )
                    .fill(DS.Proactive.barColor)
                    .frame(width: DS.Proactive.barWidth)
                }
        } else {
            content
        }
    }
}

struct ReplyQuoteLabel: View {
    let quote: String
    let onTap: () -> Void

    var body: some View {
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
struct TaskProcessDisclosure: View {
    let steps: [TaskStep]
    let startedAt: Date
    let finishedAt: Date
    let isExpanded: Bool
    let onToggle: () -> Void

    /// 折叠箭头占位宽度，展开后的竖线对齐到箭头中心
    private static let chevronWidth: CGFloat = 10
    /// 步骤列表左侧竖线宽度
    private static let ruleWidth: CGFloat = 1

    var body: some View {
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

/// 回复下方的操作栏：拷贝、引用与完成时间（仅本叶子观察 hoverTracker，悬停任意块零正文重算）
struct ReplyActionBar: View {
    let replyId: String
    let text: String
    let date: Date
    var hoverTracker: ReplyHoverTracker
    let onQuote: () -> Void

    @State private var copied = false
    private static let copiedFeedbackDuration: Duration = .seconds(1.5)
    private static let iconBoxSize: CGFloat = 20

    var body: some View {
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
        .opacity(hoverTracker.hoveredReplyId == replyId ? 1 : 0)
    }
}

/// 会话上下文重置分割线
struct ContextResetDivider: View {
    let date: Date

    var body: some View {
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
struct SystemMessageRow: View {
    let text: String
    let date: Date

    /// 胶囊最大宽度，避免长文案铺满整行
    private static let maxWidth: CGFloat = 480
    /// 胶囊垂直内边距
    private static let verticalPadding: CGFloat = 4

    var body: some View {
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
        .padding(.vertical, Self.verticalPadding)
        .background(.fill.quaternary, in: Capsule())
        .overlay {
            Capsule()
                .strokeBorder(DS.Stroke.subtleBorder, lineWidth: DS.Stroke.hairline)
        }
        .frame(maxWidth: Self.maxWidth)
        .frame(maxWidth: .infinity)
        .help(timeStr)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(text), \(timeStr)")
    }
}

/// 任务失败 / 已停止的状态行：右对齐紧贴用户消息，重试就在旁边
struct TaskStatusFooter: View {
    let task: DispatchTask
    let onRetry: () -> Void

    var body: some View {
        let failed = task.status == .failed
        HStack(alignment: .firstTextBaseline, spacing: DS.Spacing.sm) {
            Image(systemName: failed ? "exclamationmark.circle.fill" : "stop.circle")
                .foregroundStyle(failed ? AnyShapeStyle(.red) : AnyShapeStyle(.tertiary))
            Text(failed ? (task.errorMessage ?? L("投递失败", "Delivery failed")) : L("已停止", "Stopped"))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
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
