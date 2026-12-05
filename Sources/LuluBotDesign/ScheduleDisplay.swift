import LuluBotCore
import SwiftUI

/// 定时任务的状态文案与颜色（Mac Bot 详情弹框与 iOS Bot 详情页共用）
extension BotSchedule {
    /// 上次触发是否失败
    public var isFailed: Bool {
        if case .failed = lastStatus { return true }
        return false
    }

    /// 状态圆点颜色：失败橙色，启用品牌色，暂停灰色
    public var statusColor: Color {
        if isFailed { return .orange }
        return enabled ? BrandTheme.accent : Color.secondary.opacity(0.45)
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
            : L("会话模式：主会话", "Session: Main Conversation")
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
