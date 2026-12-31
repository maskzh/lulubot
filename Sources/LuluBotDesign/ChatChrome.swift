import LuluBotClient
import LuluBotCore
import SwiftUI

// 对话页的外框组件：顶部无底色会话标题、用户气泡外观、输入框发送 / 停止按钮（Mac 与 iOS 共用）

/// Bot 定时任务状态胶囊：启用计数与告警色（顶部会话标题与 iOS 首页列表共用）
public struct BotScheduleBadge: View {
    let enabledCount: Int
    let alertLevel: ScheduleAlertLevel?

    /// 告警胶囊浅底不透明度
    private static let alertBadgeFillOpacity: Double = 0.14

    public init(enabledCount: Int, alertLevel: ScheduleAlertLevel? = nil) {
        self.enabledCount = enabledCount
        self.alertLevel = alertLevel
    }

    public var body: some View {
        if enabledCount > 0 || alertLevel != nil {
            HStack(spacing: DS.Spacing.xxs) {
                if enabledCount > 0 {
                    Image(systemName: "clock.fill")
                        .font(.caption2.weight(.semibold))
                        .frame(height: DS.FontSize.xs)
                } else {
                    // 感叹号用错误红，和时钟区分开（时钟为红时退回品牌色）
                    Image(systemName: "clock.badge.exclamationmark.fill")
                        .font(.caption2.weight(.semibold))
                        .frame(height: DS.FontSize.xs)
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.red, alertLevel == .error ? BrandTheme.accent : foregroundColor)
                }
                if enabledCount > 0 {
                    Text("\(enabledCount)")
                        .font(.caption2.weight(.semibold).monospacedDigit())
                }
            }
            .foregroundStyle(foregroundColor)
            .padding(.horizontal, DS.Spacing.sm)
            .padding(.vertical, DS.Control.modelTagVerticalPadding)
            .background(backgroundStyle, in: Capsule())
            .fixedSize()
        }
    }

    private var foregroundColor: Color {
        switch alertLevel {
        case .error: return .red
        case .warning: return .orange
        case nil: return BrandTheme.accent
        }
    }

    private var backgroundStyle: AnyShapeStyle {
        switch alertLevel {
        case .error: return AnyShapeStyle(Color.red.opacity(Self.alertBadgeFillOpacity))
        case .warning: return AnyShapeStyle(Color.orange.opacity(Self.alertBadgeFillOpacity))
        case nil: return AnyShapeStyle(BrandTheme.subtleTintFill)
        }
    }
}

/// Bot 开放话题数微胶囊：多话题时展示计数，其他话题有忙碌或未读时高亮（顶部会话标题共用）
public struct BotThreadBadge: View {
    let openCount: Int
    /// 当前话题之外是否存在忙碌或有未读的开放话题
    let hasOtherActivity: Bool

    public init(openCount: Int, hasOtherActivity: Bool = false) {
        self.openCount = openCount
        self.hasOtherActivity = hasOtherActivity
    }

    public var body: some View {
        if openCount > 1 {
            HStack(spacing: DS.Spacing.xxs) {
                Image(systemName: "bubble.left.fill")
                    .font(.caption2.weight(.semibold))
                    .frame(height: DS.FontSize.xs)
                Text("\(openCount)")
                    .font(.caption2.weight(.semibold).monospacedDigit())
            }
            .foregroundStyle(hasOtherActivity ? AnyShapeStyle(BrandTheme.accent) : AnyShapeStyle(.secondary))
            .padding(.horizontal, DS.Spacing.sm)
            .padding(.vertical, DS.Control.modelTagVerticalPadding)
            .background(hasOtherActivity ? BrandTheme.subtleTintFill : AnyShapeStyle(.fill.tertiary), in: Capsule())
            .fixedSize()
            .accessibilityLabel(
                hasOtherActivity
                    ? L("\(openCount) 个会话，其他会话有新动态", "\(openCount) sessions, other sessions have activity")
                    : L("\(openCount) 个会话", "\(openCount) sessions")
            )
        }
    }
}

/// 顶部无底色的当前 Bot 会话标题：头像（右下角状态徽标）+ 左对齐双行
/// - 非默认话题：上行话题标题，下行 Bot 名 + Agent 图标 +（可选）模型名与思考等级
/// - 默认话题：上行 Bot 名 + Agent 图标 + 定时任务 / 话题数徽标，下行模型名与思考等级
public struct BotSessionHeader: View {
    let bot: Bot
    let status: BotRuntimeStatus
    let agent: ExternalAgent?
    var threadTitle: String? = nil
    var modelSummary: BotModelSummary? = nil
    var enabledScheduleCount: Int = 0
    var scheduleAlertLevel: ScheduleAlertLevel? = nil
    var scheduleAlertSummary: String? = nil
    /// 该 Bot 的开放话题数
    var openThreadCount: Int = 0
    /// 当前话题之外是否存在忙碌或有未读的开放话题
    var hasOtherThreadActivity: Bool = false

    public init(
        bot: Bot,
        status: BotRuntimeStatus,
        agent: ExternalAgent? = nil,
        threadTitle: String? = nil,
        modelSummary: BotModelSummary? = nil,
        enabledScheduleCount: Int = 0,
        scheduleAlertLevel: ScheduleAlertLevel? = nil,
        scheduleAlertSummary: String? = nil,
        openThreadCount: Int = 0,
        hasOtherThreadActivity: Bool = false
    ) {
        self.bot = bot
        self.status = status
        self.agent = agent
        self.threadTitle = threadTitle
        self.modelSummary = modelSummary
        self.enabledScheduleCount = enabledScheduleCount
        self.scheduleAlertLevel = scheduleAlertLevel
        self.scheduleAlertSummary = scheduleAlertSummary
        self.openThreadCount = openThreadCount
        self.hasOtherThreadActivity = hasOtherThreadActivity
    }

    /// 跟踪动态字号，使副标题行内 Agent 图标与副标题文字及模型图标保持等高
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private static let avatarSize: CGFloat = DS.Avatar.md
    /// Agent 品牌图标相对语义字号大写字高的放大系数（该图标自带留白，需与模型厂商图标视觉等大）
    private static let agentIconScale: CGFloat = 1.5
    /// 顶栏第二行副标题语义字号（使用 footnote，文字与行内图标共用同一数据源）
    private static let subtitleTextStyle: Font.TextStyle = .footnote
    /// 双行态主副标题之间的紧凑垂直间距
    private static let twoLineSpacing: CGFloat = 0
    /// 副标题行内图标与文字间距
    private static let subtitleSpacing: CGFloat = DS.Spacing.xs

    /// Agent 品牌图标边长：随语义字号与动态字号同步缩放
    private func agentIconSize(for textStyle: Font.TextStyle) -> CGFloat {
        ModelTagTypography.iconSize(for: textStyle, dynamicTypeSize: dynamicTypeSize) * Self.agentIconScale
    }

    public var body: some View {
        HStack(spacing: DS.Spacing.sm) {
            BotAvatar(bot: bot, size: Self.avatarSize, status: status.state)
            VStack(alignment: .leading, spacing: Self.twoLineSpacing) {
                if let threadTitle, !threadTitle.isEmpty {
                    threadLines(threadTitle: threadTitle)
                } else {
                    defaultLines
                }
            }
        }
        .help(helpText)
    }

    /// 非默认话题：上行话题标题（主色加粗），下行 Bot 名 + Agent 图标 + 可选模型摘要
    private func threadLines(threadTitle: String) -> some View {
        VStack(alignment: .leading, spacing: Self.twoLineSpacing) {
            Text(threadTitle)
                .font(.body.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
            HStack(spacing: Self.subtitleSpacing) {
                // Bot 名与 Agent 图标优先完整展示，模型名空间不足时尾部截断
                Text(bot.name)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(1)
                if let agent {
                    AgentBrandIcon(agent: agent, size: agentIconSize(for: Self.subtitleTextStyle))
                        .accessibilityLabel(agent.name)
                        .layoutPriority(1)
                }
                if let modelSummary {
                    Text("·")
                        .foregroundStyle(.secondary)
                    ModelProviderIcon(provider: modelSummary.provider)
                    Text(modelSummary.displayName)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if let effort = modelSummary.effort {
                        BotEffortIcon(effort: effort)
                    }
                }
            }
            .modelIndicatorFont(Self.subtitleTextStyle)
        }
    }

    /// 默认话题：上行 Bot 名 + Agent 图标 + 定时任务 / 话题数徽标，下行模型摘要
    private var defaultLines: some View {
        VStack(alignment: .leading, spacing: Self.twoLineSpacing) {
            HStack(spacing: Self.subtitleSpacing) {
                Text(bot.name)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let agent {
                    AgentBrandIcon(agent: agent, size: agentIconSize(for: .body))
                        .accessibilityLabel(agent.name)
                }
                BotScheduleBadge(
                    enabledCount: enabledScheduleCount,
                    alertLevel: scheduleAlertLevel
                )
                BotThreadBadge(
                    openCount: openThreadCount,
                    hasOtherActivity: hasOtherThreadActivity
                )
            }
            if let modelSummary {
                HStack(spacing: Self.subtitleSpacing) {
                    ModelProviderIcon(provider: modelSummary.provider)
                    Text(modelSummary.displayName)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if let effort = modelSummary.effort {
                        BotEffortIcon(effort: effort)
                    }
                }
                .modelIndicatorFont(Self.subtitleTextStyle)
            }
        }
    }

    private var helpText: String {
        var parts = [agent?.name, threadTitle, modelSummary?.detailLabel, statusText].compactMap { $0 }
        if enabledScheduleCount > 0 {
            parts.append(L("\(enabledScheduleCount) 个定时任务已启用", "\(enabledScheduleCount) scheduled tasks enabled"))
        }
        if let scheduleAlertSummary, !scheduleAlertSummary.isEmpty {
            parts.append(scheduleAlertSummary)
        }
        return parts.joined(separator: " · ")
    }

    private var statusText: String {
        switch status.state {
        case .working: return status.message ?? L("正在处理", "Working")
        case .blocked: return L("等待你处理", "Needs Input")
        case .running: return L("运行中", "Running")
        case .idle: return L("空闲", "Idle")
        case .offline: return L("未启动", "Offline")
        }
    }
}

extension View {
    /// 用户消息气泡外观：品牌色圆角底（与输入框胶囊同曲率）
    public func userBubbleSurface() -> some View {
        padding(.horizontal, DS.Bubble.horizontalPadding)
            .padding(.vertical, DS.Bubble.verticalPadding)
            .background(BrandTheme.userBubbleFill, in: RoundedRectangle(cornerRadius: DS.Radius.bubble, style: .continuous))
    }
}

/// 输入框右侧的发送 / 停止按钮：发送上传中显示克制加载指示，有内容时为品牌色发送，无内容且有进行中任务时为玻璃停止，否则为灰色不可用
public struct ComposerSendButton: View {
    let canSubmit: Bool
    let canStop: Bool
    let isSending: Bool
    /// 立即发送菜单的副标题（nil 表示当前不提供立即发送：Agent 空闲）
    let sendNowHint: String?
    let onSubmit: () -> Void
    let onSubmitNow: () -> Void
    let onStop: () -> Void

    public init(
        canSubmit: Bool,
        canStop: Bool,
        isSending: Bool = false,
        sendNowHint: String? = nil,
        onSubmit: @escaping () -> Void,
        onSubmitNow: @escaping () -> Void = {},
        onStop: @escaping () -> Void
    ) {
        self.canSubmit = canSubmit
        self.canStop = canStop
        self.isSending = isSending
        self.sendNowHint = sendNowHint
        self.onSubmit = onSubmit
        self.onSubmitNow = onSubmitNow
        self.onStop = onStop
    }

    /// 不可用态箭头不透明度
    private static let disabledForegroundOpacity: Double = 0.28
    /// 不可用态圆底不透明度
    private static let disabledFillOpacity: Double = 0.08

    public var body: some View {
        // 语音按钮由调用方在 .voice 时另行放置（VoiceToggleButton），这里只处理发送与停止
        switch ComposerActionResolver.kind(canSubmit: canSubmit, canStop: canStop, isSending: isSending, canTranscribeVoice: false) {
        case .sending:
            ProgressView()
                .controlSize(.small)
                .frame(width: DS.Control.composerButtonSize, height: DS.Control.composerButtonSize)
                .background(.primary.opacity(Self.disabledFillOpacity), in: Circle())
                .accessibilityLabel(L("正在发送", "Sending"))
                .help(L("正在发送", "Sending"))
        case .stop:
            Button(action: onStop) {
                Image(systemName: "stop.fill")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.primary)
                    .frame(width: DS.Control.composerButtonSize, height: DS.Control.composerButtonSize)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .circle)
            .accessibilityLabel(L("停止", "Stop"))
            .help(L("停止 (⌘.)", "Stop (⌘.)"))
        case .send:
            #if canImport(UIKit)
            if let sendNowHint {
                // iOS 有进行中任务且输入框有内容：单击发送，长按立即发送；视觉保持不变
                sendIcon
                    .accessibilityHidden(true)
                    .overlay {
                        SendNowPressOverlay(
                            accessibilityLabel: L("发送", "Send"),
                            menu: { SendNowMenu.model(hint: sendNowHint, action: { onSubmitNow() }) },
                            onTap: onSubmit
                        )
                    }
            } else {
                sendButton(help: L("发送 (↩)", "Send (↩)"))
            }
            #else
            // Mac 不提供长按菜单；有进行中任务时提示 ⌃↩ 立即发送
            sendButton(
                help: sendNowHint == nil
                    ? L("发送 (↩)", "Send (↩)")
                    : L("发送 (↩) · 立即发送 (⌃↩)", "Send (↩) · Send Now (⌃↩)")
            )
            #endif
        case .voice, .disabled:
            Image(systemName: "arrow.up")
                .font(.subheadline.weight(.bold))
                .foregroundStyle(.primary.opacity(Self.disabledForegroundOpacity))
                .frame(width: DS.Control.composerButtonSize, height: DS.Control.composerButtonSize)
                .background(.primary.opacity(Self.disabledFillOpacity), in: Circle())
                .accessibilityLabel(L("发送", "Send"))
                .help(L("发送 (↩)", "Send (↩)"))
        }
    }

    /// 普通发送按钮（Mac 与没有立即发送菜单的场景共用）
    private func sendButton(help: String) -> some View {
        Button(action: onSubmit) { sendIcon }
            .buttonStyle(.plain)
            .accessibilityLabel(L("发送", "Send"))
            .help(help)
    }

    /// 品牌色圆形发送图标（立即发送的长按命中层覆盖在它之上，视觉不随交互方式变化）
    private var sendIcon: some View {
        Image(systemName: "arrow.up")
            .font(.subheadline.weight(.bold))
            .foregroundStyle(.white)
            .frame(width: DS.Control.composerButtonSize, height: DS.Control.composerButtonSize)
            .background(BrandTheme.accent, in: Circle())
            .contentShape(Circle())
    }
}

/// 「回到底部」浮层圆形玻璃按钮（Mac 与 iOS 共用外观；滚离底部期间收到新消息时在玻璃外侧叠未读计数徽标）
public struct TranscriptJumpToBottomButton: View {
    /// 固定占位槽总高度（按钮直径 + 底部留白），隐藏时保持尺寸不变以避免宿主容器坍缩位移
    public static var containerHeight: CGFloat { DS.Control.jumpToBottomSize + DS.Spacing.md }

    let isVisible: Bool
    let unreadCount: Int
    let onTap: () -> Void

    public init(isVisible: Bool, unreadCount: Int = 0, onTap: @escaping () -> Void) {
        self.isVisible = isVisible
        self.unreadCount = unreadCount
        self.onTap = onTap
    }

    public var body: some View {
        // 固定占位容器：显隐切换时固有尺寸恒定不变，防止 iOS UIHostingController 或 Mac overlay 坍缩，
        // 把正在退场的交互玻璃按钮推到下方输入框区域；同时禁用玻璃材质化退场与焦点环，仅原地平滑淡出。
        ZStack {
            if isVisible {
                Button(action: onTap) {
                    Image(systemName: "arrow.down")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .frame(width: DS.Control.jumpToBottomSize, height: DS.Control.jumpToBottomSize)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .linkPointer()
                .glassEffect(.regular.interactive(), in: .circle)
                .glassEffectTransition(.identity)
                // 未读徽标必须绘制在玻璃容器之外，避免被 Liquid Glass 合成盖住或按下时裁切
                .overlay(alignment: .topTrailing) {
                    if unreadCount > 0 {
                        UnreadCountBadge(count: unreadCount)
                            .offset(x: DS.Control.jumpUnreadBadgeOffset, y: -DS.Control.jumpUnreadBadgeOffset)
                            .allowsHitTesting(false)
                    }
                }
                .accessibilityLabel(
                    unreadCount > 0
                        ? L("回到底部，\(UnreadCountBadge.label(for: unreadCount)) 条未读", "Scroll to Bottom, \(UnreadCountBadge.label(for: unreadCount)) unread")
                        : L("回到底部", "Scroll to Bottom")
                )
                .help(L("回到底部", "Scroll to Bottom"))
                .transition(.opacity)
            }
        }
        .frame(width: DS.Control.jumpToBottomSize, height: DS.Control.jumpToBottomSize)
        .padding(.bottom, DS.Spacing.md)
        .allowsHitTesting(isVisible)
        .animation(DS.Motion.quick, value: isVisible)
    }
}
