import Foundation

// MARK: - 原生托管定时任务（schedule_create / schedule_list / schedule_update / schedule_delete）

extension BotCollaboration {
    /// 创建属于当前 Bot 的定时任务（cron / delay_seconds / fire_at 三选一）
    public func scheduleCreate(
        name: String,
        prompt: String,
        cron: String? = nil,
        delaySeconds: Int? = nil,
        fireAt: String? = nil,
        sessionMode: String? = nil,
        maxRuns: Int? = nil,
        sessionRotateRuns: Int? = nil,
        now: Date = Date(),
        calendar: Calendar = .current
    ) throws -> String {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { throw Failure.invalid("name 不能为空") }
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPrompt.isEmpty else { throw Failure.invalid("prompt 不能为空") }
        if let maxRuns, maxRuns < 1 {
            throw Failure.invalid("max_runs 必须是大于 0 的整数")
        }
        try Self.validateSessionRotateRuns(sessionRotateRuns)
        let parsedSessionMode = try Self.parseSessionMode(sessionMode)

        let trimmedCron = cron?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let trimmedFireAt = fireAt?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let specifiedCount = [trimmedCron != nil, delaySeconds != nil, trimmedFireAt != nil].filter { $0 }.count
        guard specifiedCount == 1 else {
            throw Failure.invalid("cron、delay_seconds、fire_at 必须且只能指定其中一项")
        }

        let kind: ScheduleKind
        let nextFireAt: Date
        if let trimmedCron {
            let parsed: CronExpression
            do {
                parsed = try CronExpression(trimmedCron)
            } catch {
                throw Failure.invalid(error.localizedDescription)
            }
            guard let next = parsed.nextFireDate(after: now, calendar: calendar) else {
                throw Failure.invalid("Cron 表达式「\(trimmedCron)」在可预期时间内没有未来触发时间")
            }
            kind = .cron(expression: parsed.rawValue)
            nextFireAt = next
        } else if let delaySeconds {
            guard delaySeconds > 0 else {
                throw Failure.invalid("delay_seconds 必须是大于 0 的整数")
            }
            let targetDate = now.addingTimeInterval(TimeInterval(delaySeconds))
            kind = .once(fireAt: targetDate)
            nextFireAt = targetDate
        } else if let trimmedFireAt {
            guard let targetDate = Self.parseISO8601Date(trimmedFireAt) else {
                throw Failure.invalid("fire_at 格式无效，请使用 ISO-8601 格式（如 2026-12-05T09:00:00+08:00）")
            }
            guard targetDate > now else {
                throw Failure.invalid("fire_at 必须是晚于当前时间的未来时间")
            }
            kind = .once(fireAt: targetDate)
            nextFireAt = targetDate
        } else {
            throw Failure.invalid("缺少触发规则")
        }

        let schedule = BotSchedule(
            id: BotSchedule.makeId(name: trimmedName),
            botId: caller.id,
            name: trimmedName,
            kind: kind,
            prompt: trimmedPrompt,
            sessionMode: parsedSessionMode,
            enabled: true,
            createdAt: now,
            nextFireAt: nextFireAt,
            maxRuns: maxRuns,
            sessionRotateRuns: sessionRotateRuns
        )
        try dispatcher.store.upsertSchedule(schedule)
        dispatcher.store.notifyChanged()

        return "已创建定时任务：\n\(Self.formatScheduleDetail(schedule))"
    }

    /// 列出当前 Bot 的定时任务；传入 `id` 返回单个任务详情（含完整 `prompt`），`includePrompt` 为 `true` 时列表项附带完整 `prompt`
    public func scheduleList(
        id: String? = nil,
        includeDisabled: Bool = true,
        includePrompt: Bool = false
    ) throws -> String {
        if let trimmedId = id?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
            guard let existing = dispatcher.store.schedule(id: trimmedId) else {
                throw Failure.invalid("未找到定时任务「\(trimmedId)」，请先用 schedule_list 查看")
            }
            guard existing.botId == caller.id else {
                throw Failure.invalid("定时任务「\(trimmedId)」不属于当前 Bot，无权查看")
            }
            return Self.formatScheduleDetail(existing, includePrompt: true)
        }
        let items = dispatcher.store.schedules(for: caller.id).filter { includeDisabled || $0.enabled }
        guard !items.isEmpty else {
            return includeDisabled
                ? "当前「\(caller.name)」还没有定时任务。"
                : "当前「\(caller.name)」没有已启用的定时任务。"
        }
        return items.map { Self.formatScheduleSummary($0, includePrompt: includePrompt) }.joined(separator: "\n")
    }

    /// 更新当前 Bot 的指定定时任务（权限隔离：仅可修改自己的任务）
    public func scheduleUpdate(
        id: String,
        name: String? = nil,
        prompt: String? = nil,
        cron: String? = nil,
        fireAt: String? = nil,
        enabled: Bool? = nil,
        maxRuns: Int? = nil,
        sessionRotateRuns: Int? = nil,
        now: Date = Date(),
        calendar: Calendar = .current
    ) throws -> String {
        let trimmedId = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedId.isEmpty else { throw Failure.invalid("id 不能为空") }
        guard let existing = dispatcher.store.schedule(id: trimmedId) else {
            throw Failure.invalid("未找到定时任务「\(trimmedId)」，请先用 schedule_list 查看")
        }
        guard existing.botId == caller.id else {
            throw Failure.invalid("定时任务「\(trimmedId)」不属于当前 Bot，无权修改")
        }

        let trimmedCron = cron?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let trimmedFireAt = fireAt?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        guard !(trimmedCron != nil && trimmedFireAt != nil) else {
            throw Failure.invalid("cron 与 fire_at 不能同时指定")
        }
        if let maxRuns, maxRuns < 1 {
            throw Failure.invalid("max_runs 必须是大于 0 的整数")
        }
        try Self.validateSessionRotateRuns(sessionRotateRuns)

        var updatedKind = existing.kind
        var ruleChanged = false
        if let trimmedCron {
            let parsed: CronExpression
            do {
                parsed = try CronExpression(trimmedCron)
            } catch {
                throw Failure.invalid(error.localizedDescription)
            }
            updatedKind = .cron(expression: parsed.rawValue)
            ruleChanged = true
        } else if let trimmedFireAt {
            guard let targetDate = Self.parseISO8601Date(trimmedFireAt) else {
                throw Failure.invalid("fire_at 格式无效，请使用 ISO-8601 格式（如 2026-12-05T09:00:00+08:00）")
            }
            guard targetDate > now else {
                throw Failure.invalid("fire_at 必须是晚于当前时间的未来时间")
            }
            updatedKind = .once(fireAt: targetDate)
            ruleChanged = true
        }

        let updatedName: String
        if let name {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw Failure.invalid("name 不能为空") }
            updatedName = trimmed
        } else {
            updatedName = existing.name
        }

        let updatedPrompt: String
        if let prompt {
            let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw Failure.invalid("prompt 不能为空") }
            updatedPrompt = trimmed
        } else {
            updatedPrompt = existing.prompt
        }

        let targetEnabled = enabled ?? existing.enabled
        let reEnabling = targetEnabled && (!existing.enabled || existing.nextFireAt == nil)
        let nextFireAt: Date?
        if !targetEnabled {
            nextFireAt = nil
        } else if ruleChanged || reEnabling {
            switch updatedKind {
            case .cron(let expr):
                guard let parsed = try? CronExpression(expr),
                      let computed = parsed.nextFireDate(after: now, calendar: calendar) else {
                    throw Failure.invalid("Cron 表达式「\(expr)」无法计算未来触发时间")
                }
                nextFireAt = computed
            case .once(let date):
                guard date > now else {
                    throw Failure.invalid("一次性任务的触发时间已过，请同时传入新的 fire_at 或改用 cron")
                }
                nextFireAt = date
            }
        } else {
            nextFireAt = existing.nextFireAt
        }

        guard let updated = try dispatcher.store.updateSchedule(id: trimmedId, { item in
            item.name = updatedName
            item.prompt = updatedPrompt
            item.kind = updatedKind
            item.enabled = targetEnabled
            item.nextFireAt = nextFireAt
            if let maxRuns {
                item.maxRuns = maxRuns
            }
            if let sessionRotateRuns {
                item.sessionRotateRuns = sessionRotateRuns
            }
            // 名称或指令变了：本代会话下一轮重新下发完整 prompt
            if item.name != existing.name || item.prompt != existing.prompt {
                item.sessionRuns = 0
            }
        }) else {
            throw Failure.invalid("未找到定时任务「\(trimmedId)」")
        }
        dispatcher.store.notifyChanged()

        return "已更新定时任务：\n\(Self.formatScheduleDetail(updated))"
    }

    /// 删除当前 Bot 的指定定时任务（权限隔离：仅可删除自己的任务）
    public func scheduleDelete(id: String) throws -> String {
        let trimmedId = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedId.isEmpty else { throw Failure.invalid("id 不能为空") }
        guard let existing = dispatcher.store.schedule(id: trimmedId) else {
            throw Failure.invalid("未找到定时任务「\(trimmedId)」，请先用 schedule_list 查看")
        }
        guard existing.botId == caller.id else {
            throw Failure.invalid("定时任务「\(trimmedId)」不属于当前 Bot，无权删除")
        }
        try dispatcher.store.deleteSchedule(id: trimmedId)
        dispatcher.store.notifyChanged()
        return "已删除定时任务「\(existing.name)」（\(existing.id)）。"
    }

    // MARK: - 日期解析与格式化

    static func parseISO8601Date(_ raw: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: raw) { return date }

        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        if let date = standard.date(from: raw) { return date }

        // 兼容未带时区偏移的本地 ISO-8601（如 2026-12-05T09:00:00 或 2026-12-05 09:00）
        let localFormats = ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd HH:mm"]
        for format in localFormats {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = .current
            formatter.dateFormat = format
            if let date = formatter.date(from: raw) { return date }
        }
        return nil
    }

    private static func formatLocalDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss ZZZZZ"
        return formatter.string(from: date)
    }

    private static func formatRule(_ kind: ScheduleKind) -> String {
        switch kind {
        case .cron(let expr): return "cron: \(expr)"
        case .once(let date): return "once: \(formatLocalDate(date))"
        }
    }

    private static func parseSessionMode(_ raw: String?) throws -> ScheduleSessionMode? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().nilIfEmpty else {
            return nil
        }
        guard let mode = ScheduleSessionMode(rawValue: trimmed) else {
            throw Failure.invalid("session_mode 无效，请传入 isolated 或 main")
        }
        return mode
    }

    private static func formatSessionMode(_ mode: ScheduleSessionMode) -> String {
        switch mode {
        case .isolated: return "isolated（独立后台会话）"
        case .main: return "main（主会话）"
        }
    }

    private static func validateSessionRotateRuns(_ value: Int?) throws {
        if let value, value < 1 {
            throw Failure.invalid("session_rotate_runs 必须是大于 0 的整数")
        }
    }

    private static func formatSessionModeShort(_ mode: ScheduleSessionMode) -> String {
        switch mode {
        case .isolated: return "独立会话"
        case .main: return "主会话"
        }
    }

    private static func formatScheduleDetail(_ schedule: BotSchedule, includePrompt: Bool = false) -> String {
        var lines = [
            "- id: \(schedule.id)",
            "- name: \(schedule.name)",
            "- status: \(schedule.enabled ? "已启用" : "已暂停")",
            "- session_mode: \(formatSessionMode(schedule.sessionMode))",
            "- session_rotate_runs: \(schedule.effectiveSessionRotateRuns)（独立会话跑满后换新会话，当前会话已跑 \(schedule.sessionRuns) 轮）",
            "- rule: \(formatRule(schedule.kind))",
            "- next_fire_at: \(schedule.nextFireAt.map(formatLocalDate) ?? "无")"
        ]
        if let maxRuns = schedule.maxRuns {
            lines.append("- runs: \(schedule.fireCount)/\(maxRuns)")
        } else {
            lines.append("- runs: \(schedule.fireCount)")
        }
        if let lastFiredAt = schedule.lastFiredAt {
            let statusDesc: String
            switch schedule.lastStatus {
            case .triggered: statusDesc = "已触发"
            case .failed(let msg): statusDesc = "失败（\(msg)）"
            case nil: statusDesc = "未知"
            }
            lines.append("- last_fired_at: \(formatLocalDate(lastFiredAt))（\(statusDesc)）")
        }
        if includePrompt {
            lines.append("- prompt:\n\(schedule.prompt)")
        }
        return lines.joined(separator: "\n")
    }

    private static func formatScheduleSummary(_ schedule: BotSchedule, includePrompt: Bool = false) -> String {
        let stateTag = schedule.enabled ? "已启用" : "已暂停"
        let runsText = schedule.maxRuns.map { "\(schedule.fireCount)/\($0)" } ?? "\(schedule.fireCount)"
        let nextText = schedule.nextFireAt.map { "下次 \(formatLocalDate($0))" } ?? "无下次触发"
        var extras = [stateTag, formatSessionModeShort(schedule.sessionMode), formatRule(schedule.kind), nextText, "已执行 \(runsText) 次"]
        if let lastFiredAt = schedule.lastFiredAt {
            switch schedule.lastStatus {
            case .failed(let msg):
                extras.append("上次失败 \(formatLocalDate(lastFiredAt))：\(msg)")
            case .triggered, nil:
                extras.append("上次 \(formatLocalDate(lastFiredAt))")
            }
        }
        let summary = "- [\(schedule.id)] \(schedule.name)（\(extras.joined(separator: " · "))）"
        guard includePrompt else { return summary }
        let indentedPrompt = schedule.prompt
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { "  \($0)" }
            .joined(separator: "\n")
        return "\(summary)\n  prompt:\n\(indentedPrompt)"
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
