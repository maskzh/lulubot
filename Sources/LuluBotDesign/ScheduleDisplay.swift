import LuluBotCore
import SwiftUI

/// 定时任务的状态文案与颜色（Mac Bot 详情弹框与 iOS Bot 详情页共用）
extension BotSchedule {
    /// 上次触发是否失败
    public var isFailed: Bool {
        if case .failed = lastStatus { return true }
        return false
    }

    /// 已暂停定时任务左侧状态圆点的不透明度
    private static let pausedDotOpacity: Double = 0.45

    /// 状态圆点颜色：上次失败红色警示，已启用绿色，已暂停浅灰
    public var statusColor: Color {
        if isFailed { return DS.StatusColor.error }
        return enabled ? DS.StatusColor.idle : Color.secondary.opacity(Self.pausedDotOpacity)
    }

    /// 单行副标题：失败 · 周期或时间 · 会话模式 · 下次 / 已暂停
    public var statusSubtitle: String {
        var parts: [String] = []
        if isFailed { parts.append(L("失败", "Failed")) }
        switch kind {
        case .cron(let expr):
            parts.append(expr)
            parts.append(Self.sessionModeShortLabel(sessionMode))
            if !enabled {
                parts.append(L("已暂停", "Paused"))
            } else if let next = nextFireAt {
                parts.append(L("下次 ", "Next ") + Self.shortTime(next))
            } else {
                parts.append(L("无下次", "No next run"))
            }
        case .once(let date):
            parts.append(L("单次 ", "Once ") + Self.shortTime(date))
            parts.append(Self.sessionModeShortLabel(sessionMode))
            if !enabled { parts.append(L("已暂停", "Paused")) }
        }
        return parts.joined(separator: " · ")
    }

    /// 完整说明（会话模式、执行次数、上次执行或失败详情），多行
    public var statusDetail: String {
        let modeLine = sessionMode == .isolated
            ? L("会话模式：独立后台会话", "Session: Isolated Background")
            : L("会话模式：主会话", "Session: Main Session")
        var lines: [String] = [name, statusSubtitle, modeLine]
        if let maxRuns {
            lines.append(L("已执行 \(fireCount)/\(maxRuns) 次", "\(fireCount)/\(maxRuns) runs"))
        } else {
            lines.append(L("已执行 \(fireCount) 次", "\(fireCount) runs"))
        }
        if let lastFiredAt {
            switch lastStatus {
            case .failed(let message):
                lines.append(L("上次失败：\(Self.shortTime(lastFiredAt))", "Last failed: \(Self.shortTime(lastFiredAt))"))
                if !message.isEmpty { lines.append(L("失败详情：\(message)", "Error: \(message)")) }
            case .triggered, nil:
                lines.append(L("上次执行：\(Self.shortTime(lastFiredAt))", "Last run: \(Self.shortTime(lastFiredAt))"))
            }
        } else if case .failed(let message) = lastStatus, !message.isEmpty {
            lines.append(L("失败详情：\(message)", "Error: \(message)"))
        }
        return lines.joined(separator: "\n")
    }

    private static func sessionModeShortLabel(_ mode: ScheduleSessionMode) -> String {
        switch mode {
        case .isolated: return L("独立会话", "Isolated")
        case .main: return L("主会话", "Main")
        }
    }

    private static func shortTime(_ date: Date) -> String {
        let calendar = Calendar.current
        let locale = L10n.locale
        let time = date.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(locale))
        if calendar.isDateInToday(date) { return time }
        if calendar.isDateInTomorrow(date) { return L("明天 \(time)", "Tomorrow \(time)") }
        if calendar.isDateInYesterday(date) { return L("昨天 \(time)", "Yesterday \(time)") }
        return date.formatted(Date.FormatStyle().month(.twoDigits).day(.twoDigits).hour().minute().locale(locale))
    }
}

/// 定时任务独立后台会话的状态胶囊展示模型（Mac 与 iOS 共用）
public struct ScheduleSessionBadge {
    /// 后台定时会话状态胶囊浅底不透明度
    private static let fillOpacity: Double = 0.14
    /// 后台定时会话状态胶囊内的状态点直径
    public static let dotSize: CGFloat = DS.Spacing.sm

    public let label: String
    public let dotColor: Color
    public let textColor: Color
    public let fillColor: AnyShapeStyle

    /// 从后台定时会话状态推导胶囊展示；空闲或离线时返回 nil
    public static func make(from status: BotRuntimeStatus) -> ScheduleSessionBadge? {
        if status.state == .blocked {
            return ScheduleSessionBadge(
                label: L("需确认", "Needs Input"),
                dotColor: DS.StatusColor.blocked,
                textColor: DS.StatusColor.blocked,
                fillColor: AnyShapeStyle(DS.StatusColor.blocked.opacity(fillOpacity))
            )
        }
        if ScheduleAlertTracker.normalizedErrorMessage(from: status) != nil {
            return ScheduleSessionBadge(
                label: L("异常", "Error"),
                dotColor: DS.StatusColor.error,
                textColor: DS.StatusColor.error,
                fillColor: AnyShapeStyle(DS.StatusColor.error.opacity(fillOpacity))
            )
        }
        switch status.state {
        case .working, .running:
            return ScheduleSessionBadge(
                label: L("执行中", "Running"),
                dotColor: DS.StatusColor.working,
                textColor: DS.StatusColor.working,
                fillColor: AnyShapeStyle(DS.StatusColor.working.opacity(fillOpacity))
            )
        case .idle, .blocked, .offline:
            return nil
        }
    }

    /// 后台定时会话补充说明（阻塞提示 / 异常错误 / 实时状态消息）
    public static func detailMessage(from status: BotRuntimeStatus) -> String? {
        if let blocked = status.blocked?.message?.trimmingCharacters(in: .whitespacesAndNewlines), !blocked.isEmpty {
            return blocked
        }
        if let error = ScheduleAlertTracker.normalizedErrorMessage(from: status) {
            return error
        }
        if let message = status.message?.trimmingCharacters(in: .whitespacesAndNewlines), !message.isEmpty {
            return message
        }
        return nil
    }
}

/// 后台定时会话状态胶囊（Mac 与 iOS 共用）
public struct ScheduleSessionStatusBadge: View {
    let badge: ScheduleSessionBadge

    public init(badge: ScheduleSessionBadge) {
        self.badge = badge
    }

    public var body: some View {
        HStack(spacing: DS.Spacing.xs) {
            Circle()
                .fill(badge.dotColor)
                .frame(width: ScheduleSessionBadge.dotSize, height: ScheduleSessionBadge.dotSize)
            Text(badge.label)
                .font(.caption2.weight(.medium))
                .foregroundStyle(badge.textColor)
                .lineLimit(1)
        }
        .textCase(nil)
        .padding(.horizontal, DS.Spacing.sm)
        .padding(.vertical, DS.Spacing.xxs)
        .background(badge.fillColor, in: Capsule())
    }
}
