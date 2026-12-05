import LuluBotCore
import SwiftUI

// 对话页的外框组件：顶部 Bot 胶囊、用户气泡外观、输入框发送 / 停止按钮（Mac 与 iOS 共用）

/// 定时任务与后台定时会话的聚合告警级别（用于顶栏胶囊警示着色）
public enum ScheduleAlertLevel: Equatable {
    /// 存在失败的定时任务或后台定时会话等待确认
    case warning
    /// 后台定时会话上报异常错误
    case error
}

/// 顶部居中的当前 Bot 胶囊内容：头像（右下角状态徽标）+ 名称 + 已启用定时任务 / 活跃子 Agent 计数
public struct BotSessionHeader: View {
    let bot: Bot
    let status: BotRuntimeStatus
    let agentName: String?
    var activeSubagentCount: Int = 0
    var enabledScheduleCount: Int = 0
    var scheduleAlertLevel: ScheduleAlertLevel? = nil
    var scheduleAlertSummary: String? = nil

    public init(
        bot: Bot,
        status: BotRuntimeStatus,
        agentName: String?,
        activeSubagentCount: Int = 0,
        enabledScheduleCount: Int = 0,
        scheduleAlertLevel: ScheduleAlertLevel? = nil,
        scheduleAlertSummary: String? = nil
    ) {
        self.bot = bot
        self.status = status
        self.agentName = agentName
        self.activeSubagentCount = activeSubagentCount
        self.enabledScheduleCount = enabledScheduleCount
        self.scheduleAlertLevel = scheduleAlertLevel
        self.scheduleAlertSummary = scheduleAlertSummary
    }

    private static let avatarSize: CGFloat = 24 * DS.platformScale
    /// 告警胶囊浅底不透明度
    private static let alertBadgeFillOpacity: Double = 0.14

    public var body: some View {
        HStack(spacing: DS.Spacing.md) {
            // 胶囊在玻璃容器内，伸出的部分会被玻璃盖住，鹿鹿整个缩进头像位
            BotAvatar(bot: bot, size: Self.avatarSize, overflows: false)
                .overlay(alignment: .bottomTrailing) {
                    BotStatusBadge(state: status.state, avatarSize: Self.avatarSize, isLead: bot.isLead)
                }
            Text(bot.name)
                .font(.body.weight(.semibold))
                .lineLimit(1)
                .fixedSize()
            if enabledScheduleCount > 0 || scheduleAlertLevel != nil {
                HStack(spacing: 3 * DS.platformScale) {
                    Image(systemName: enabledScheduleCount > 0 ? "clock.fill" : "clock.badge.exclamationmark.fill")
                        .font(.caption2.weight(.semibold))
                    if enabledScheduleCount > 0 {
                        Text("\(enabledScheduleCount)")
                            .font(.caption2.weight(.semibold).monospacedDigit())
                    }
                }
                .foregroundStyle(scheduleBadgeForeground)
                .padding(.horizontal, DS.Spacing.sm)
                .padding(.vertical, 2 * DS.platformScale)
                .background(scheduleBadgeBackground, in: Capsule())
            }
            if activeSubagentCount > 0 {
                HStack(spacing: 3 * DS.platformScale) {
                    Image(systemName: "cpu")
                        .font(.caption2.weight(.semibold))
                    Text("\(activeSubagentCount)")
                        .font(.caption2.weight(.semibold).monospacedDigit())
                }
                .foregroundStyle(BrandTheme.accent)
                .padding(.horizontal, DS.Spacing.sm)
                .padding(.vertical, 2 * DS.platformScale)
                .background(BrandTheme.subtleTintFill, in: Capsule())
            }
        }
        .padding(.trailing, DS.Spacing.xs)
        .help(helpText)
    }

    private var scheduleBadgeForeground: Color {
        switch scheduleAlertLevel {
        case .error: return .red
        case .warning: return .orange
        case nil: return BrandTheme.accent
        }
    }

    private var scheduleBadgeBackground: AnyShapeStyle {
        switch scheduleAlertLevel {
        case .error: return AnyShapeStyle(Color.red.opacity(Self.alertBadgeFillOpacity))
        case .warning: return AnyShapeStyle(Color.orange.opacity(Self.alertBadgeFillOpacity))
        case nil: return AnyShapeStyle(BrandTheme.subtleTintFill)
        }
    }

    private var helpText: String {
        var parts = [agentName, statusText].compactMap { $0 }
        if enabledScheduleCount > 0 {
            parts.append(L("\(enabledScheduleCount) 个定时任务已启用", "\(enabledScheduleCount) scheduled tasks enabled"))
        }
        if let scheduleAlertSummary, !scheduleAlertSummary.isEmpty {
            parts.append(scheduleAlertSummary)
        }
        if activeSubagentCount > 0 {
            parts.append(L("\(activeSubagentCount) 个子 Agent 运行中", "\(activeSubagentCount) active subagents"))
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

/// 回复下方操作栏（拷贝、引用、时间）的尺寸
public enum ReplyActionBarStyle {
    /// 图标按钮边长，也是操作栏的高度（Mac 悬停才显示但始终占位，iOS 同高留白，两端回复间距一致）
    public static let iconBoxSize: CGFloat = 20 * DS.platformScale
}

/// 用户消息气泡的尺寸
public enum UserBubbleStyle {
    /// 气泡左侧最小留白，保证用户消息靠右对齐
    public static let leadingInset: CGFloat = 80 * DS.platformScale
    /// 气泡内容水平内边距
    public static let horizontalPadding: CGFloat = 13 * DS.platformScale
    /// 气泡内容垂直内边距
    public static let verticalPadding: CGFloat = 9 * DS.platformScale
}

extension View {
    /// 用户消息气泡外观：品牌色圆角底（与输入框胶囊同曲率）
    public func userBubbleSurface() -> some View {
        padding(.horizontal, UserBubbleStyle.horizontalPadding)
            .padding(.vertical, UserBubbleStyle.verticalPadding)
            .background(BrandTheme.userBubbleFill, in: RoundedRectangle(cornerRadius: DS.Radius.bubble, style: .continuous))
    }
}

/// 输入框右侧的发送 / 停止按钮：有内容时为品牌色发送，无内容且有进行中任务时为玻璃停止，否则为灰色不可用
public struct ComposerSendButton: View {
    let canSubmit: Bool
    let canStop: Bool
    let onSubmit: () -> Void
    let onStop: () -> Void

    public init(canSubmit: Bool, canStop: Bool, onSubmit: @escaping () -> Void, onStop: @escaping () -> Void) {
        self.canSubmit = canSubmit
        self.canStop = canStop
        self.onSubmit = onSubmit
        self.onStop = onStop
    }

    /// 不可用态箭头不透明度
    private static let disabledForegroundOpacity: Double = 0.28
    /// 不可用态圆底不透明度
    private static let disabledFillOpacity: Double = 0.08

    public var body: some View {
        let size = DS.Control.composerButtonSize
        if !canSubmit, canStop {
            Button(action: onStop) {
                Image(systemName: "stop.fill")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.primary)
                    .frame(width: size, height: size)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .circle)
            .accessibilityLabel(L("停止", "Stop"))
            .help(L("停止 (⌘.)", "Stop (⌘.)"))
        } else if canSubmit {
            Button(action: onSubmit) {
                Image(systemName: "arrow.up")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.white)
                    .frame(width: size, height: size)
                    .background(BrandTheme.accent, in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L("发送", "Send"))
            .help(L("发送 (↩)", "Send (↩)"))
        } else {
            Image(systemName: "arrow.up")
                .font(.subheadline.weight(.bold))
                .foregroundStyle(.primary.opacity(Self.disabledForegroundOpacity))
                .frame(width: size, height: size)
                .background(.primary.opacity(Self.disabledFillOpacity), in: Circle())
                .accessibilityLabel(L("发送", "Send"))
                .help(L("发送 (↩)", "Send (↩)"))
        }
    }
}
