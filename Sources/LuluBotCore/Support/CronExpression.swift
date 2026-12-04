import Foundation

/// 标准 5 段 Cron 表达式解析与下次触发时间计算器（分 时 日 月 周，按本地/指定时区计算）
public struct CronExpression: Equatable, Sendable, CustomStringConvertible {
    /// 5 段 Cron 固定字段数
    private static let expectedFieldCount = 5
    /// 向前搜索下次触发时间的最大年数（覆盖 2 月 29 日跨世纪闰年间隔）
    private static let maxSearchYears = 8
    /// 星期日允许写 7（自动归一化为 0）
    private static let sundayAliasValue = 7

    public enum ParseError: LocalizedError, Equatable {
        case invalidFieldCount(actual: Int)
        case invalidField(field: String, raw: String, reason: String)

        public var errorDescription: String? {
            switch self {
            case .invalidFieldCount(let actual):
                return "Cron 表达式必须包含 5 段（分 时 日 月 周），当前为 \(actual) 段"
            case .invalidField(let field, let raw, let reason):
                return "Cron 字段「\(field)」无效（\(raw)）：\(reason)"
            }
        }
    }

    public let rawValue: String
    public let minutes: Set<Int>
    public let hours: Set<Int>
    public let daysOfMonth: Set<Int>
    public let months: Set<Int>
    /// 星期集合（0 = 周日, 1 = 周一, ..., 6 = 周六）
    public let daysOfWeek: Set<Int>
    /// 日（dayOfMonth）字段是否为通配 `*`
    public let isDayOfMonthWildcard: Bool
    /// 周（dayOfWeek）字段是否为通配 `*`
    public let isDayOfWeekWildcard: Bool

    public var description: String { rawValue }

    public init(_ expression: String) throws {
        let normalized = expression
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        guard normalized.count == Self.expectedFieldCount else {
            throw ParseError.invalidFieldCount(actual: normalized.count)
        }

        self.rawValue = normalized.joined(separator: " ")
        self.minutes = try Self.parseField(normalized[0], name: "分", range: 0...59)
        self.hours = try Self.parseField(normalized[1], name: "时", range: 0...23)
        self.daysOfMonth = try Self.parseField(normalized[2], name: "日", range: 1...31)
        self.months = try Self.parseField(normalized[3], name: "月", range: 1...12)
        let rawWeekdays = try Self.parseField(normalized[4], name: "周", range: 0...Self.sundayAliasValue)
        self.daysOfWeek = Set(rawWeekdays.map { $0 == Self.sundayAliasValue ? 0 : $0 })
        self.isDayOfMonthWildcard = normalized[2] == "*"
        self.isDayOfWeekWildcard = normalized[4] == "*"
    }

    /// 计算严格晚于 `date` 的下一次触发时间（精确到整分钟，秒归零）
    public func nextFireDate(after date: Date, calendar: Calendar = .current) -> Date? {
        // 从 date 的下一整分钟开始搜索
        var startComponents = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        startComponents.second = 0
        startComponents.nanosecond = 0
        guard let baseMinute = calendar.date(from: startComponents),
              var candidate = calendar.date(byAdding: .minute, value: 1, to: baseMinute) else {
            return nil
        }

        let startYear = calendar.component(.year, from: candidate)
        let maxYear = startYear + Self.maxSearchYears

        while true {
            let comps = calendar.dateComponents([.year, .month, .day, .hour, .minute, .weekday], from: candidate)
            guard let year = comps.year,
                  let month = comps.month,
                  let day = comps.day,
                  let hour = comps.hour,
                  let minute = comps.minute,
                  let weekday = comps.weekday else {
                return nil
            }
            if year > maxYear { return nil }

            // 1. 匹配月份
            if !months.contains(month) {
                guard let nextMonthStart = calendar.date(from: DateComponents(year: year, month: month + 1, day: 1, hour: 0, minute: 0)) else {
                    return nil
                }
                candidate = nextMonthStart
                continue
            }

            // 2. 匹配日期（Vixie Cron 语义：日与周均非通配时取并集，否则取交集）
            let cronWeekday = weekday - 1 // Calendar.weekday: 1=周日..7=周六 -> 0..6
            if !matchesDay(dayOfMonth: day, dayOfWeek: cronWeekday) {
                guard let nextDayStart = calendar.date(from: DateComponents(year: year, month: month, day: day + 1, hour: 0, minute: 0)) else {
                    return nil
                }
                candidate = nextDayStart
                continue
            }

            // 3. 匹配小时
            if !hours.contains(hour) {
                guard let nextHourStart = calendar.date(byAdding: .hour, value: 1, to: candidate) else {
                    return nil
                }
                var hComps = calendar.dateComponents([.year, .month, .day, .hour], from: nextHourStart)
                hComps.minute = 0
                hComps.second = 0
                guard let aligned = calendar.date(from: hComps) else { return nil }
                candidate = aligned > candidate ? aligned : nextHourStart
                continue
            }

            // 4. 匹配分钟
            if !minutes.contains(minute) {
                guard let nextMinute = calendar.date(byAdding: .minute, value: 1, to: candidate) else {
                    return nil
                }
                candidate = nextMinute
                continue
            }

            return candidate
        }
    }

    private func matchesDay(dayOfMonth: Int, dayOfWeek: Int) -> Bool {
        let domMatch = daysOfMonth.contains(dayOfMonth)
        let dowMatch = daysOfWeek.contains(dayOfWeek)
        if !isDayOfMonthWildcard && !isDayOfWeekWildcard {
            return domMatch || dowMatch
        }
        return domMatch && dowMatch
    }

    // MARK: - 字段解析

    private static func parseField(_ raw: String, name: String, range: ClosedRange<Int>) throws -> Set<Int> {
        let parts = raw.split(separator: ",", omittingEmptySubsequences: false)
        guard !parts.isEmpty else {
            throw ParseError.invalidField(field: name, raw: raw, reason: "字段不能为空")
        }

        var values = Set<Int>()
        for partSub in parts {
            let part = String(partSub)
            guard !part.isEmpty else {
                throw ParseError.invalidField(field: name, raw: raw, reason: "包含空列表项")
            }

            let stepParts = part.split(separator: "/", omittingEmptySubsequences: false)
            guard stepParts.count <= 2 else {
                throw ParseError.invalidField(field: name, raw: raw, reason: "步长格式错误")
            }

            let base = String(stepParts[0])
            let step: Int
            if stepParts.count == 2 {
                guard let parsedStep = Int(stepParts[1]), parsedStep > 0 else {
                    throw ParseError.invalidField(field: name, raw: raw, reason: "步长必须是正整数")
                }
                step = parsedStep
            } else {
                step = 1
            }

            let span: ClosedRange<Int>
            if base == "*" {
                span = range
            } else if base.contains("-") {
                let bounds = base.split(separator: "-", omittingEmptySubsequences: false)
                guard bounds.count == 2,
                      let start = Int(bounds[0]),
                      let end = Int(bounds[1]) else {
                    throw ParseError.invalidField(field: name, raw: raw, reason: "范围格式错误")
                }
                guard range.contains(start), range.contains(end) else {
                    throw ParseError.invalidField(field: name, raw: raw, reason: "数值超出允许范围 \(range.lowerBound)-\(range.upperBound)")
                }
                guard start <= end else {
                    throw ParseError.invalidField(field: name, raw: raw, reason: "范围起点不能大于终点")
                }
                span = start...end
            } else {
                guard let single = Int(base) else {
                    throw ParseError.invalidField(field: name, raw: raw, reason: "不是有效整数")
                }
                guard range.contains(single) else {
                    throw ParseError.invalidField(field: name, raw: raw, reason: "数值超出允许范围 \(range.lowerBound)-\(range.upperBound)")
                }
                if stepParts.count == 2 {
                    span = single...range.upperBound
                } else {
                    span = single...single
                }
            }

            var current = span.lowerBound
            while current <= span.upperBound {
                values.insert(current)
                current += step
            }
        }

        guard !values.isEmpty else {
            throw ParseError.invalidField(field: name, raw: raw, reason: "未匹配任何有效值")
        }
        return values
    }
}
