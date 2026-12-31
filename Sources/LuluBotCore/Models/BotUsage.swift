import Foundation

/// Bot 当前上下文与配额用量快照（由 agy usage 或 Claude Code statusLine 上报）
public struct BotUsage: Codable, Equatable, Sendable {
    /// 百分比下限
    private static let minPercent = 0
    /// 百分比上限
    private static let maxPercent = 100
    /// agy 5 小时窗口标识
    private static let agyFiveHourWindow = "5h"
    /// agy 7 天窗口标识
    private static let agyWeeklyWindow = "weekly"
    /// 倒计时最小分钟数
    private static let minCountdownMinutes = 1
    /// 每分钟秒数
    private static let secondsPerMinute: TimeInterval = 60
    /// 每小时分钟数
    private static let minutesPerHour = 60
    /// 每天小时数
    private static let hoursPerDay = 24
    /// 每天分钟数
    private static let minutesPerDay = hoursPerDay * minutesPerHour

    /// 当前上下文已用百分比（0–100）
    public var contextUsedPercent: Int?
    /// 5 小时已用百分比（0–100）
    public var fiveHourUsedPercent: Int?
    /// 7 天已用百分比（0–100）
    public var sevenDayUsedPercent: Int?
    /// 5 小时窗口重置时间
    public var fiveHourResetsAt: Date?
    /// 7 天窗口重置时间
    public var sevenDayResetsAt: Date?
    /// 最近更新时间
    public var updatedAt: Date?

    public init(
        contextUsedPercent: Int? = nil,
        fiveHourUsedPercent: Int? = nil,
        sevenDayUsedPercent: Int? = nil,
        fiveHourResetsAt: Date? = nil,
        sevenDayResetsAt: Date? = nil,
        updatedAt: Date? = nil
    ) {
        self.contextUsedPercent = contextUsedPercent
        self.fiveHourUsedPercent = fiveHourUsedPercent
        self.sevenDayUsedPercent = sevenDayUsedPercent
        self.fiveHourResetsAt = fiveHourResetsAt
        self.sevenDayResetsAt = sevenDayResetsAt
        self.updatedAt = updatedAt
    }

    /// 三项百分比是否全部为空
    public var isEmpty: Bool {
        contextUsedPercent == nil && fiveHourUsedPercent == nil && sevenDayUsedPercent == nil
    }

    /// 详情页用量只读行条目（Mac 与 iOS 共用展示口径）
    public struct DisplayItem: Identifiable, Equatable, Sendable {
        public let id: String
        public let label: String
        public let value: String

        public init(id: String, label: String, value: String) {
            self.id = id
            self.label = label
            self.value = value
        }
    }

    /// 按固定顺序（上下文 → 5 小时用量 → 7 天用量）导出可展示的用量行
    public var displayItems: [DisplayItem] {
        var items: [DisplayItem] = []
        if let contextUsedPercent {
            items.append(DisplayItem(id: "context", label: L("上下文", "Context"), value: "\(contextUsedPercent)%"))
        }
        if let fiveHourUsedPercent {
            items.append(DisplayItem(
                id: "5h",
                label: L("5 小时用量", "5-Hour Usage"),
                value: Self.formatQuota(usedPercent: fiveHourUsedPercent, resetsAt: fiveHourResetsAt)
            ))
        }
        if let sevenDayUsedPercent {
            items.append(DisplayItem(
                id: "7d",
                label: L("7 天用量", "7-Day Usage"),
                value: Self.formatQuota(usedPercent: sevenDayUsedPercent, resetsAt: sevenDayResetsAt)
            ))
        }
        return items
    }

    /// 忽略 updatedAt 比较用量百分比与重置时间是否一致（用于避免无实质变化时的重复广播）
    public func hasSamePercentages(as other: BotUsage?) -> Bool {
        guard let other else { return false }
        return contextUsedPercent == other.contextUsedPercent
            && fiveHourUsedPercent == other.fiveHourUsedPercent
            && sevenDayUsedPercent == other.sevenDayUsedPercent
            && fiveHourResetsAt == other.fiveHourResetsAt
            && sevenDayResetsAt == other.sevenDayResetsAt
    }

    /// 合并更新：新值非 nil 覆盖旧值，旧值保留，并更新 updatedAt；上报了 5h/7d 百分比时同步更新对应重置时间
    public func merging(_ newer: BotUsage) -> BotUsage {
        let mergedFiveHourResetsAt = newer.fiveHourUsedPercent != nil
            ? newer.fiveHourResetsAt
            : (newer.fiveHourResetsAt ?? fiveHourResetsAt)
        let mergedSevenDayResetsAt = newer.sevenDayUsedPercent != nil
            ? newer.sevenDayResetsAt
            : (newer.sevenDayResetsAt ?? sevenDayResetsAt)
        return BotUsage(
            contextUsedPercent: newer.contextUsedPercent ?? contextUsedPercent,
            fiveHourUsedPercent: newer.fiveHourUsedPercent ?? fiveHourUsedPercent,
            sevenDayUsedPercent: newer.sevenDayUsedPercent ?? sevenDayUsedPercent,
            fiveHourResetsAt: mergedFiveHourResetsAt,
            sevenDayResetsAt: mergedSevenDayResetsAt,
            updatedAt: newer.updatedAt ?? updatedAt
        )
    }

    /// 格式化配额文案：重置时间未过期时附带倒计时，过期或缺失时仅显示百分比
    public static func formatQuota(
        usedPercent: Int,
        resetsAt: Date?,
        now: Date = Date(),
        isChinese: Bool = L10n.resolved == .zhHans
    ) -> String {
        guard let resetsAt, resetsAt > now else {
            return "\(usedPercent)%"
        }
        let totalMinutes = max(
            minCountdownMinutes,
            Int(ceil(resetsAt.timeIntervalSince(now) / secondsPerMinute))
        )
        let countdown: String
        if totalMinutes >= minutesPerDay {
            let days = totalMinutes / minutesPerDay
            let hours = (totalMinutes % minutesPerDay) / minutesPerHour
            if isChinese {
                countdown = hours == 0 ? "\(days) 天后重置" : "\(days) 天 \(hours) 小时后重置"
            } else {
                countdown = hours == 0 ? "\(days)d" : "\(days)d \(hours)h"
            }
        } else if totalMinutes >= minutesPerHour {
            let hours = totalMinutes / minutesPerHour
            let minutes = totalMinutes % minutesPerHour
            if isChinese {
                countdown = minutes == 0 ? "\(hours) 小时后重置" : "\(hours) 小时 \(minutes) 分后重置"
            } else {
                countdown = minutes == 0 ? "\(hours)h" : "\(hours)h \(minutes)m"
            }
        } else {
            countdown = isChinese ? "\(totalMinutes) 分钟后重置" : "\(totalMinutes)m"
        }
        return isChinese
            ? "\(usedPercent)% · \(countdown)"
            : "\(usedPercent)% · resets in \(countdown)"
    }

    /// 解析 `agy usage --json` 输出
    public static func parseAgyUsage(data: Data, modelName: String?) -> BotUsage? {
        guard let payload = try? JSONDecoder().decode(AgyUsagePayload.self, from: data),
              let groups = payload.command?.data?.groups,
              !groups.isEmpty else {
            return nil
        }

        let selected = selectAgyGroup(from: groups, modelName: modelName)
        var fiveHour: Int?
        var sevenDay: Int?
        var fiveHourResetsAt: Date?
        var sevenDayResetsAt: Date?
        for bucket in selected.buckets ?? [] {
            guard let remaining = bucket.remainingFraction else { continue }
            let used = clampPercent((1.0 - remaining) * 100.0)
            let resetDate = parseISO8601Date(bucket.resetTime)
            switch bucket.window?.lowercased() {
            case agyFiveHourWindow:
                fiveHour = used
                fiveHourResetsAt = resetDate
            case agyWeeklyWindow:
                sevenDay = used
                sevenDayResetsAt = resetDate
            default:
                break
            }
        }
        guard fiveHour != nil || sevenDay != nil else { return nil }
        return BotUsage(
            contextUsedPercent: nil,
            fiveHourUsedPercent: fiveHour,
            sevenDayUsedPercent: sevenDay,
            fiveHourResetsAt: fiveHourResetsAt,
            sevenDayResetsAt: sevenDayResetsAt,
            updatedAt: Date()
        )
    }

    /// 解析 Claude Code `statusLine` stdin JSON
    public static func parseClaudeStatusLine(data: Data) -> BotUsage? {
        guard let payload = try? JSONDecoder().decode(ClaudeStatusLinePayload.self, from: data) else {
            return nil
        }
        let context = payload.contextWindow?.usedPercentage.map(clampPercent)
        let fiveHour = payload.rateLimits?.fiveHour?.usedPercentage.map(clampPercent)
        let sevenDay = payload.rateLimits?.sevenDay?.usedPercentage.map(clampPercent)
        let usage = BotUsage(
            contextUsedPercent: context,
            fiveHourUsedPercent: fiveHour,
            sevenDayUsedPercent: sevenDay,
            fiveHourResetsAt: payload.rateLimits?.fiveHour?.resetsAt,
            sevenDayResetsAt: payload.rateLimits?.sevenDay?.resetsAt,
            updatedAt: Date()
        )
        return usage.isEmpty ? nil : usage
    }

    fileprivate static func parseISO8601Date(_ raw: String?) -> Date? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFractional.date(from: trimmed) {
            return date
        }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: trimmed)
    }

    private static func clampPercent(_ value: Double) -> Int {
        guard value.isFinite else { return minPercent }
        return min(maxPercent, max(minPercent, Int(value.rounded())))
    }

    private static func selectAgyGroup(from groups: [AgyUsageGroup], modelName: String?) -> AgyUsageGroup {
        let trimmedModel = modelName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedModel.isEmpty {
            let lowerModel = trimmedModel.lowercased()
            if let exact = groups.first(where: { ($0.description ?? "").lowercased().contains(lowerModel) }) {
                return exact
            }
            if lowerModel.contains("claude") || lowerModel.contains("gpt") {
                if let thirdParty = groups.first(where: { group in
                    let text = "\(group.name ?? "") \(group.description ?? "")".lowercased()
                    return text.contains("claude") || text.contains("gpt")
                }) {
                    return thirdParty
                }
            }
        }
        if let gemini = groups.first(where: { group in
            let text = "\(group.name ?? "") \(group.description ?? "")".lowercased()
            return text.contains("gemini")
        }) {
            return gemini
        }
        return groups[0]
    }
}

private struct AgyUsagePayload: Decodable {
    let command: AgyUsageCommand?
}

private struct AgyUsageCommand: Decodable {
    let data: AgyUsageData?
}

private struct AgyUsageData: Decodable {
    let groups: [AgyUsageGroup]?
}

private struct AgyUsageGroup: Decodable {
    let name: String?
    let description: String?
    let buckets: [AgyUsageBucket]?
}

private struct AgyUsageBucket: Decodable {
    let window: String?
    let remainingFraction: Double?
    let resetTime: String?

    private enum CodingKeys: String, CodingKey {
        case window
        case remainingFraction = "remaining_fraction"
        case resetTime = "reset_time"
    }
}

private struct ClaudeStatusLinePayload: Decodable {
    let contextWindow: PercentageBox?
    let rateLimits: ClaudeRateLimits?

    private enum CodingKeys: String, CodingKey {
        case contextWindow = "context_window"
        case rateLimits = "rate_limits"
    }
}

private struct ClaudeRateLimits: Decodable {
    let fiveHour: ClaudeRateLimitWindow?
    let sevenDay: ClaudeRateLimitWindow?

    private enum CodingKeys: String, CodingKey {
        case fiveHour = "five_hour"
        case sevenDay = "seven_day"
    }
}

private struct ClaudeRateLimitWindow: Decodable {
    let usedPercentage: Double?
    let resetsAt: Date?

    private enum CodingKeys: String, CodingKey {
        case usedPercentage = "used_percentage"
        case resetsAt = "resets_at"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        usedPercentage = try container.decodeIfPresent(Double.self, forKey: .usedPercentage)
        if let seconds = try? container.decodeIfPresent(Double.self, forKey: .resetsAt), seconds.isFinite {
            resetsAt = Date(timeIntervalSince1970: seconds)
        } else if let rawString = try? container.decodeIfPresent(String.self, forKey: .resetsAt) {
            resetsAt = BotUsage.parseISO8601Date(rawString)
        } else {
            resetsAt = nil
        }
    }
}

private struct PercentageBox: Decodable {
    let usedPercentage: Double?

    private enum CodingKeys: String, CodingKey {
        case usedPercentage = "used_percentage"
    }
}
