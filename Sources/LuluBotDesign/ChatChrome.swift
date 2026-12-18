import LuluBotClient
import LuluBotCore
import SwiftUI

// 对话页的外框组件：顶部 Bot 胶囊、用户气泡外观、输入框发送 / 停止按钮（Mac 与 iOS 共用）

/// Bot 定时任务状态胶囊：启用计数与告警色（顶部会话胶囊与 iOS 首页列表共用）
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
                } else {
                    // 感叹号用错误红，和时钟区分开（时钟为红时退回品牌色）
                    Image(systemName: "clock.badge.exclamationmark.fill")
                        .font(.caption2.weight(.semibold))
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
            .padding(.vertical, DS.Spacing.xxs)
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

/// 多服务器场景下的服务器标识图标（无背景底色，按服务器稳定分色，与 AgentBrandIcon 同尺寸对齐）
public struct ServerBadge: View {
    let icon: ServerIcon
    let serverId: String
    var title: String? = nil
    var size: CGFloat = DS.FontSize.sm

    /// SF Symbol 光学缩放比例（抵消方正系统图标与带留白品牌 Logo 之间的视觉面积差）
    private static let opticalScale: CGFloat = 0.75
    /// FNV-1a 64 位初始偏移基数（保证跨重启同服务器配色稳定）
    private static let fnvOffsetBasis: UInt64 = 14_695_981_039_346_656_037
    /// FNV-1a 64 位质数乘子
    private static let fnvPrime: UInt64 = 1_099_511_628_211
    /// 服务器分色色板（避开告警红/橙与品牌焦糖色，避免与定时任务状态混淆）
    private static let palette: [Color] = [.blue, .teal, .indigo, .purple, .green, .cyan]

    public init(icon: ServerIcon, serverId: String, title: String? = nil, size: CGFloat = DS.FontSize.sm) {
        self.icon = icon
        self.serverId = serverId
        self.title = title
        self.size = size
    }

    public var body: some View {
        Image(systemName: icon.symbolName)
            .font(.system(size: size * Self.opticalScale, weight: .medium))
            .foregroundStyle(Self.tintColor(for: serverId))
            .fixedSize()
            .accessibilityLabel(title ?? icon.label)
    }

    /// 按 serverId 稳定映射到色板颜色
    private static func tintColor(for serverId: String) -> Color {
        var hash = fnvOffsetBasis
        for byte in serverId.utf8 {
            hash ^= UInt64(byte)
            hash &*= fnvPrime
        }
        return palette[Int(hash % UInt64(palette.count))]
    }
}

/// 顶部居中的当前 Bot 胶囊内容：头像（右下角状态徽标）+ 名称 + Agent 品牌图标 + 可选服务器图标 + 已启用定时任务计数
public struct BotSessionHeader: View {
    let bot: Bot
    let status: BotRuntimeStatus
    let agent: ExternalAgent?
    var enabledScheduleCount: Int = 0
    var scheduleAlertLevel: ScheduleAlertLevel? = nil
    var scheduleAlertSummary: String? = nil
    /// 多服务器时标识所属服务器（ID、名称与图标），单服传 nil
    var serverId: String? = nil
    var serverTitle: String? = nil
    var serverIcon: ServerIcon? = nil

    public init(
        bot: Bot,
        status: BotRuntimeStatus,
        agent: ExternalAgent? = nil,
        enabledScheduleCount: Int = 0,
        scheduleAlertLevel: ScheduleAlertLevel? = nil,
        scheduleAlertSummary: String? = nil,
        serverId: String? = nil,
        serverTitle: String? = nil,
        serverIcon: ServerIcon? = nil
    ) {
        self.bot = bot
        self.status = status
        self.agent = agent
        self.enabledScheduleCount = enabledScheduleCount
        self.scheduleAlertLevel = scheduleAlertLevel
        self.scheduleAlertSummary = scheduleAlertSummary
        self.serverId = serverId
        self.serverTitle = serverTitle
        self.serverIcon = serverIcon
    }

    private static let avatarSize: CGFloat = DS.Avatar.md
    /// 名称右侧 Agent 与服务器图标统一边长（略小于正文字高，视觉克制不抢名称焦点）
    private static let accessoryIconSize: CGFloat = DS.FontSize.sm

    public var body: some View {
        HStack(spacing: DS.Spacing.md) {
            BotAvatar(bot: bot, size: Self.avatarSize, status: status.state)
            HStack(spacing: DS.Spacing.sm) {
                Text(bot.name)
                    .font(.body.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: DS.Control.sessionHeaderTitleMaxWidth)
                    .fixedSize()
                if let agent {
                    AgentBrandIcon(agent: agent, size: Self.accessoryIconSize)
                        .accessibilityLabel(agent.name)
                }
                if let serverIcon {
                    ServerBadge(
                        icon: serverIcon,
                        serverId: serverId ?? serverTitle ?? "",
                        title: serverTitle,
                        size: Self.accessoryIconSize
                    )
                }
                BotScheduleBadge(
                    enabledCount: enabledScheduleCount,
                    alertLevel: scheduleAlertLevel
                )
            }
        }
        .padding(.trailing, DS.Spacing.xs)
        .help(helpText)
    }

    private var helpText: String {
        var parts = [serverTitle, agent?.name, statusText].compactMap { $0 }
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
    /// 立即发送菜单的副标题（nil 表示当前不提供立即发送：群聊或 Agent 空闲）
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
