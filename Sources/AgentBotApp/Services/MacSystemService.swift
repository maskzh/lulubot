import AppKit
import AgentBotCore
import EventKit
import Foundation
import ServiceManagement
import UserNotifications

/// macOS 原生系统能力执行引擎（运行在已签名的 AgentBot.app 主进程内，统一承接 TCC 权限）：
/// - Apple 提醒事项（EventKit）
/// - Apple 日历（EventKit）
/// - Apple 备忘录（AppleScript）
/// - Apple 快捷指令（/usr/bin/shortcuts）
/// - 系统通知（UserNotifications）、剪贴板（NSPasteboard）、打开 App/文件/URL（NSWorkspace）
/// - 登录时自动启动（SMAppService）
@MainActor
final class MacSystemService: NSObject, UNUserNotificationCenterDelegate {
    private let eventStore = EKEventStore()
    private var notificationAuthorized = false
    /// 点击系统通知时回调对应 Bot ID
    var onOpenBotFromNotification: ((String) -> Void)?

    override init() {
        super.init()
        if Bundle.main.bundleURL.pathExtension == "app" {
            UNUserNotificationCenter.current().delegate = self
        }
    }

    // MARK: - 登录时自动启动（SMAppService）

    var isLaunchAtLoginEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    func setLaunchAtLogin(_ enabled: Bool) throws {
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }

    // MARK: - 桥接分发入口（供 agentbot-mcp 调用）

    func execute(request: SystemActionRequest, settings: FeatureSettings) async -> SystemActionResponse {
        do {
            let output = try await dispatch(request: request, settings: settings)
            return SystemActionResponse(id: request.id, ok: true, output: output)
        } catch {
            return SystemActionResponse(id: request.id, ok: false, output: error.localizedDescription)
        }
    }

    private func dispatch(request: SystemActionRequest, settings: FeatureSettings) async throws -> String {
        let args = request.arguments
        switch request.action {
        case "reminders_list":
            guard settings.enableReminders else { throw ServiceError.disabled("提醒事项") }
            return try await listReminders(
                listName: nonEmpty(args["list"]),
                includeCompleted: parseBool(args["include_completed"]),
                query: nonEmpty(args["query"])
            )

        case "reminders_create":
            guard settings.enableReminders else { throw ServiceError.disabled("提醒事项") }
            return try await createReminder(
                title: try require(args, "title"),
                dueDateString: nonEmpty(args["due_date"]),
                listName: nonEmpty(args["list"]),
                notes: nonEmpty(args["notes"]),
                priority: nonEmpty(args["priority"])
            )

        case "reminders_complete":
            guard settings.enableReminders else { throw ServiceError.disabled("提醒事项") }
            return try await completeReminder(
                id: nonEmpty(args["id"]),
                title: nonEmpty(args["title"])
            )

        case "calendar_list_events":
            guard settings.enableCalendar else { throw ServiceError.disabled("日历") }
            return try await listCalendarEvents(
                startDateString: nonEmpty(args["start_date"]),
                endDateString: nonEmpty(args["end_date"]),
                calendarName: nonEmpty(args["calendar"])
            )

        case "calendar_create_event":
            guard settings.enableCalendar else { throw ServiceError.disabled("日历") }
            return try await createCalendarEvent(
                title: try require(args, "title"),
                startDateString: try require(args, "start_date"),
                endDateString: nonEmpty(args["end_date"]),
                allDay: parseBool(args["all_day"]),
                calendarName: nonEmpty(args["calendar"]),
                location: nonEmpty(args["location"]),
                notes: nonEmpty(args["notes"])
            )

        case "notes_search":
            guard settings.enableNotes else { throw ServiceError.disabled("备忘录") }
            return try await searchNotes(
                query: nonEmpty(args["query"]),
                folder: nonEmpty(args["folder"]),
                limit: Int(args["limit"] ?? "") ?? 10
            )

        case "notes_create":
            guard settings.enableNotes else { throw ServiceError.disabled("备忘录") }
            return try await createNote(
                title: try require(args, "title"),
                body: args["body"] ?? "",
                folder: nonEmpty(args["folder"])
            )

        case "shortcuts_list":
            guard settings.enableShortcuts else { throw ServiceError.disabled("快捷指令") }
            return try await listShortcuts()

        case "shortcuts_run":
            guard settings.enableShortcuts else { throw ServiceError.disabled("快捷指令") }
            return try await runShortcut(
                name: try require(args, "name"),
                input: nonEmpty(args["input"])
            )

        case "system_notify":
            guard settings.enableSystemControl else { throw ServiceError.disabled("系统通知与控制") }
            return try await postNotification(
                title: nonEmpty(args["title"]) ?? request.botName ?? "AgentBot",
                subtitle: nonEmpty(args["subtitle"]),
                body: try require(args, "body"),
                botId: request.botId
            )

        case "clipboard_read":
            guard settings.enableSystemControl else { throw ServiceError.disabled("系统通知与控制") }
            let text = NSPasteboard.general.string(forType: .string) ?? ""
            return text.isEmpty ? "（当前剪贴板无纯文本内容）" : text

        case "clipboard_write":
            guard settings.enableSystemControl else { throw ServiceError.disabled("系统通知与控制") }
            let text = try require(args, "text")
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(text, forType: .string)
            return "已写入剪贴板（\(text.count) 字）"

        case "system_open":
            guard settings.enableSystemControl else { throw ServiceError.disabled("系统通知与控制") }
            return try openTarget(try require(args, "target"))

        default:
            throw ServiceError.invalid("未知的系统能力：\(request.action)")
        }
    }

    // MARK: - 1. Apple 提醒事项（EventKit）

    private func ensureRemindersAccess() async throws {
        let status = EKEventStore.authorizationStatus(for: .reminder)
        switch status {
        case .fullAccess:
            return
        case .notDetermined:
            // 作为菜单栏应用，弹窗前激活自身确保系统权限弹窗展示在最前
            NSApp.activate()
            let granted = try await eventStore.requestFullAccessToReminders()
            guard granted else { throw ServiceError.permissionDenied("提醒事项", anchor: "Privacy_Reminders") }
        default:
            throw ServiceError.permissionDenied("提醒事项", anchor: "Privacy_Reminders")
        }
    }

    func listReminders(listName: String?, includeCompleted: Bool, query: String?) async throws -> String {
        try await ensureRemindersAccess()

        let calendars: [EKCalendar]?
        if let listName {
            let matched = eventStore.calendars(for: .reminder).filter {
                $0.title.localizedCaseInsensitiveCompare(listName) == .orderedSame
            }
            if matched.isEmpty {
                let names = eventStore.calendars(for: .reminder).map(\.title).joined(separator: "、")
                throw ServiceError.invalid("未找到提醒列表「\(listName)」，可用列表：\(names)")
            }
            calendars = matched
        } else {
            calendars = nil
        }

        let predicate: NSPredicate = includeCompleted
            ? eventStore.predicateForReminders(in: calendars)
            : eventStore.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: calendars)

        struct ReminderSnapshot: Sendable {
            let id: String
            let title: String
            let isCompleted: Bool
            let calendarTitle: String?
            let dueDate: Date?
            let priority: Int
            let notes: String?
        }

        let rawReminders: [ReminderSnapshot] = await withCheckedContinuation { continuation in
            eventStore.fetchReminders(matching: predicate) { items in
                let snapshots = (items ?? []).map { item in
                    ReminderSnapshot(
                        id: item.calendarItemIdentifier,
                        title: item.title ?? "（无标题）",
                        isCompleted: item.isCompleted,
                        calendarTitle: item.calendar?.title,
                        dueDate: item.dueDateComponents?.date,
                        priority: item.priority,
                        notes: item.notes
                    )
                }
                continuation.resume(returning: snapshots)
            }
        }

        var filtered = rawReminders
        if let query {
            let q = query.lowercased()
            filtered = filtered.filter { item in
                item.title.lowercased().contains(q)
                    || (item.notes ?? "").lowercased().contains(q)
            }
        }

        filtered.sort { lhs, rhs in
            let d1 = lhs.dueDate ?? .distantFuture
            let d2 = rhs.dueDate ?? .distantFuture
            if d1 != d2 { return d1 < d2 }
            return lhs.title < rhs.title
        }

        if filtered.isEmpty {
            return includeCompleted ? "没有匹配的提醒事项。" : "当前没有未完成的提醒事项。"
        }

        let df = Self.displayDateTimeFormatter
        let lines = filtered.prefix(80).map { item -> String in
            let mark = item.isCompleted ? "[x]" : "[ ]"
            var meta: [String] = []
            if let cal = item.calendarTitle { meta.append(cal) }
            if let due = item.dueDate { meta.append("截止 \(df.string(from: due))") }
            if item.priority > 0 { meta.append("优先级 \(Self.priorityLabel(item.priority))") }
            meta.append("id=\(item.id)")
            var line = "- \(mark) \(item.title)（\(meta.joined(separator: " · "))）"
            if let notes = item.notes?.trimmingCharacters(in: .whitespacesAndNewlines), !notes.isEmpty {
                let snippet = notes.replacingOccurrences(of: "\n", with: " ").prefix(120)
                line += "\n  备注：\(snippet)"
            }
            return line
        }
        return lines.joined(separator: "\n")
    }

    private func createReminder(
        title: String,
        dueDateString: String?,
        listName: String?,
        notes: String?,
        priority: String?
    ) async throws -> String {
        try await ensureRemindersAccess()

        let reminder = EKReminder(eventStore: eventStore)
        reminder.title = title
        reminder.notes = notes
        if let priority {
            reminder.priority = Self.parsePriority(priority)
        }

        if let listName {
            if let target = eventStore.calendars(for: .reminder).first(where: {
                $0.title.localizedCaseInsensitiveCompare(listName) == .orderedSame
            }) {
                reminder.calendar = target
            } else {
                let names = eventStore.calendars(for: .reminder).map(\.title).joined(separator: "、")
                throw ServiceError.invalid("未找到提醒列表「\(listName)」，可用列表：\(names)")
            }
        } else {
            reminder.calendar = eventStore.defaultCalendarForNewReminders()
        }

        if let dueDateString {
            guard let due = Self.parseDate(dueDateString) else {
                throw ServiceError.invalid("无法解析截止时间「\(dueDateString)」，请使用 YYYY-MM-DD HH:mm 或 ISO-8601 格式")
            }
            let components = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: due)
            reminder.dueDateComponents = components
            reminder.addAlarm(EKAlarm(absoluteDate: due))
        }

        try eventStore.save(reminder, commit: true)
        var summary = "已创建提醒「\(title)」"
        if let cal = reminder.calendar?.title { summary += "（列表：\(cal)" } else { summary += "（" }
        if let due = reminder.dueDateComponents?.date {
            summary += "，截止：\(Self.displayDateTimeFormatter.string(from: due))"
        }
        summary += "，id=\(reminder.calendarItemIdentifier)）"
        return summary
    }

    private func completeReminder(id: String?, title: String?) async throws -> String {
        try await ensureRemindersAccess()
        guard id != nil || title != nil else {
            throw ServiceError.invalid("请提供提醒事项的 id 或 title")
        }

        var target: EKReminder?
        if let id, let item = eventStore.calendarItem(withIdentifier: id) as? EKReminder {
            target = item
        } else if let title {
            let predicate = eventStore.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: nil)
            let matchedId: String? = await withCheckedContinuation { continuation in
                eventStore.fetchReminders(matching: predicate) { list in
                    let items = list ?? []
                    let found = items.first { ($0.title ?? "").localizedCaseInsensitiveCompare(title) == .orderedSame }
                        ?? items.first { ($0.title ?? "").localizedCaseInsensitiveContains(title) }
                    continuation.resume(returning: found?.calendarItemIdentifier)
                }
            }
            if let matchedId {
                target = eventStore.calendarItem(withIdentifier: matchedId) as? EKReminder
            }
        }

        guard let reminder = target else {
            throw ServiceError.invalid("未找到对应的未完成提醒事项")
        }
        reminder.isCompleted = true
        reminder.completionDate = Date()
        try eventStore.save(reminder, commit: true)
        return "已完成提醒「\(reminder.title ?? "")」"
    }

    // MARK: - 2. Apple 日历（EventKit）

    private func ensureCalendarAccess() async throws {
        let status = EKEventStore.authorizationStatus(for: .event)
        switch status {
        case .fullAccess:
            return
        case .notDetermined:
            NSApp.activate()
            let granted = try await eventStore.requestFullAccessToEvents()
            guard granted else { throw ServiceError.permissionDenied("日历", anchor: "Privacy_Calendars") }
        default:
            throw ServiceError.permissionDenied("日历", anchor: "Privacy_Calendars")
        }
    }

    func listCalendarEvents(startDateString: String?, endDateString: String?, calendarName: String?) async throws -> String {
        try await ensureCalendarAccess()

        let cal = Calendar.current
        let start = startDateString.flatMap(Self.parseDate) ?? cal.startOfDay(for: Date())
        let end: Date
        if let endStr = endDateString, let parsedEnd = Self.parseDate(endStr) {
            // 若只给了 YYYY-MM-DD（00:00），自动包含当天全天直到次日 00:00
            if endStr.count <= 10 {
                end = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: parsedEnd)) ?? parsedEnd
            } else {
                end = parsedEnd
            }
        } else {
            end = cal.date(byAdding: .day, value: 7, to: start) ?? start.addingTimeInterval(7 * 86400)
        }

        let calendars: [EKCalendar]?
        if let calendarName {
            let matched = eventStore.calendars(for: .event).filter {
                $0.title.localizedCaseInsensitiveCompare(calendarName) == .orderedSame
            }
            if matched.isEmpty {
                let names = eventStore.calendars(for: .event).map(\.title).joined(separator: "、")
                throw ServiceError.invalid("未找到日历「\(calendarName)」，可用日历：\(names)")
            }
            calendars = matched
        } else {
            calendars = nil
        }

        let predicate = eventStore.predicateForEvents(withStart: start, end: end, calendars: calendars)
        let events = eventStore.events(matching: predicate).sorted { $0.startDate < $1.startDate }

        if events.isEmpty {
            return "\(Self.displayDateFormatter.string(from: start)) 至 \(Self.displayDateFormatter.string(from: end)) 期间没有日程安排。"
        }

        let df = Self.displayDateTimeFormatter
        let dateOnly = Self.displayDateFormatter
        let timeOnly = Self.displayTimeFormatter
        let lines = events.prefix(80).map { event -> String in
            let title = event.title ?? "（无标题）"
            let timeRange: String
            if event.isAllDay {
                timeRange = "\(dateOnly.string(from: event.startDate)) 全天"
            } else if cal.isDate(event.startDate, inSameDayAs: event.endDate) {
                timeRange = "\(df.string(from: event.startDate))–\(timeOnly.string(from: event.endDate))"
            } else {
                timeRange = "\(df.string(from: event.startDate)) – \(df.string(from: event.endDate))"
            }
            var parts = [timeRange, event.calendar.title]
            if let loc = event.location?.trimmingCharacters(in: .whitespacesAndNewlines), !loc.isEmpty {
                parts.append("地点：\(loc)")
            }
            var line = "- \(title)（\(parts.joined(separator: " · "))）"
            if let notes = event.notes?.trimmingCharacters(in: .whitespacesAndNewlines), !notes.isEmpty {
                let snippet = notes.replacingOccurrences(of: "\n", with: " ").prefix(120)
                line += "\n  备注：\(snippet)"
            }
            return line
        }
        return lines.joined(separator: "\n")
    }

    private func createCalendarEvent(
        title: String,
        startDateString: String,
        endDateString: String?,
        allDay: Bool,
        calendarName: String?,
        location: String?,
        notes: String?
    ) async throws -> String {
        try await ensureCalendarAccess()

        guard let start = Self.parseDate(startDateString) else {
            throw ServiceError.invalid("无法解析开始时间「\(startDateString)」，请使用 YYYY-MM-DD HH:mm 或 ISO-8601 格式")
        }
        let end: Date
        if let endDateString {
            guard let parsed = Self.parseDate(endDateString) else {
                throw ServiceError.invalid("无法解析结束时间「\(endDateString)」")
            }
            end = parsed
        } else {
            end = allDay ? start : start.addingTimeInterval(3600)
        }

        let event = EKEvent(eventStore: eventStore)
        event.title = title
        event.startDate = start
        event.endDate = max(end, start)
        event.isAllDay = allDay
        event.location = location
        event.notes = notes

        if let calendarName {
            if let target = eventStore.calendars(for: .event).first(where: {
                $0.title.localizedCaseInsensitiveCompare(calendarName) == .orderedSame
            }) {
                event.calendar = target
            } else {
                let names = eventStore.calendars(for: .event).map(\.title).joined(separator: "、")
                throw ServiceError.invalid("未找到日历「\(calendarName)」，可用日历：\(names)")
            }
        } else {
            event.calendar = eventStore.defaultCalendarForNewEvents
        }

        try eventStore.save(event, span: .thisEvent, commit: true)
        let timeDesc = allDay
            ? "\(Self.displayDateFormatter.string(from: start)) 全天"
            : "\(Self.displayDateTimeFormatter.string(from: start)) – \(Self.displayTimeFormatter.string(from: event.endDate))"
        return "已创建日程「\(title)」（\(timeDesc)，日历：\(event.calendar.title)）"
    }

    // MARK: - 3. Apple 备忘录（Notes via AppleScript）

    private func searchNotes(query: String?, folder: String?, limit: Int) async throws -> String {
        let clampedLimit = min(max(limit, 1), 30)
        let q = Self.escapeAppleScript(query ?? "")
        let f = Self.escapeAppleScript(folder ?? "")
        let script = """
        set queryText to "\(q)"
        set folderName to "\(f)"
        set maxCount to \(clampedLimit)
        set outLines to {}
        tell application "Notes"
            if folderName is not "" then
                set noteList to every note of folder folderName
            else
                set noteList to every note
            end if
            repeat with n in noteList
                if (count of outLines) ≥ maxCount then exit repeat
                set noteName to name of n
                set notePlain to plaintext of n
                set matched to (queryText is "") or (noteName contains queryText) or (notePlain contains queryText)
                if matched then
                    set folderTitle to name of container of n
                    set snippet to notePlain
                    if (length of snippet) > 200 then
                        set snippet to text 1 thru 200 of snippet & "…"
                    end if
                    set AppleScript's text item delimiters to return
                    set snippetParts to text items of snippet
                    set AppleScript's text item delimiters to " "
                    set snippet to snippetParts as text
                    set end of outLines to "- " & noteName & "（" & folderTitle & "）：" & snippet
                end if
            end repeat
        end tell
        set AppleScript's text item delimiters to linefeed
        return outLines as text
        """
        let output = try await runAppleScript(script, appName: "备忘录")
        return output.isEmpty ? "未找到匹配的备忘录。" : output
    }

    private func createNote(title: String, body: String, folder: String?) async throws -> String {
        let htmlTitle = Self.escapeHTML(title)
        let htmlBody = body
            .components(separatedBy: .newlines)
            .map { "<div>\(Self.escapeHTML($0).isEmpty ? "<br>" : Self.escapeHTML($0))</div>" }
            .joined()
        let content = Self.escapeAppleScript("<h1>\(htmlTitle)</h1>\(htmlBody)")
        let folderName = Self.escapeAppleScript(folder ?? "")
        let script: String
        if folderName.isEmpty {
            script = """
            tell application "Notes"
                make new note with properties {body:"\(content)"}
            end tell
            """
        } else {
            script = """
            tell application "Notes"
                make new note at folder "\(folderName)" with properties {body:"\(content)"}
            end tell
            """
        }
        _ = try await runAppleScript(script, appName: "备忘录")
        return "已创建备忘录「\(title)」\(folder.map { "（文件夹：\($0)）" } ?? "")"
    }

    private func runAppleScript(_ script: String, appName: String) async throws -> String {
        do {
            let result = try await ProcessRunner.runAsync(
                executable: "/usr/bin/osascript",
                arguments: ["-e", script],
                timeout: 20
            )
            return result.trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            let msg = error.localizedDescription
            if msg.contains("-1743") || msg.localizedCaseInsensitiveContains("not authorized") {
                throw ServiceError.permissionDenied("自动化（\(appName)）", anchor: "Privacy_Automation")
            }
            throw ServiceError.invalid("操作「\(appName)」失败：\(msg)")
        }
    }

    // MARK: - 4. Apple 快捷指令（/usr/bin/shortcuts）

    private func listShortcuts() async throws -> String {
        let result = try await ProcessRunner.runAsync(
            executable: "/usr/bin/shortcuts",
            arguments: ["list"],
            timeout: 15
        )
        let names = result
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if names.isEmpty { return "本机还没有快捷指令。" }
        return names.map { "- \($0)" }.joined(separator: "\n")
    }

    private func runShortcut(name: String, input: String?) async throws -> String {
        var args = ["run", name]
        var tempInputURL: URL?
        let tempOutputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentbot-shortcut-out-\(UUID().uuidString.prefix(8)).txt")

        if let input {
            let inURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("agentbot-shortcut-in-\(UUID().uuidString.prefix(8)).txt")
            try input.write(to: inURL, atomically: true, encoding: .utf8)
            tempInputURL = inURL
            args += ["--input-path", inURL.path]
        }
        args += ["--output-path", tempOutputURL.path, "--output-type", "public.plain-text"]

        defer {
            if let tempInputURL { try? FileManager.default.removeItem(at: tempInputURL) }
            try? FileManager.default.removeItem(at: tempOutputURL)
        }

        let result = try await ProcessRunner.runAsync(
            executable: "/usr/bin/shortcuts",
            arguments: args,
            timeout: 25
        )
        let fileOutput = (try? String(contentsOf: tempOutputURL, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let stdout = result.trimmingCharacters(in: .whitespacesAndNewlines)
        let combined = !fileOutput.isEmpty ? fileOutput : stdout
        return combined.isEmpty ? "已执行快捷指令「\(name)」" : combined
    }

    // MARK: - 5. 系统通知 & 打开 App/文件/URL

    func postNotification(title: String, subtitle: String?, body: String, botId: String?) async throws -> String {
        guard Bundle.main.bundleURL.pathExtension == "app" else {
            return "已记录通知（开发运行模式无系统通知中心）：\(title) - \(body)"
        }
        let center = UNUserNotificationCenter.current()
        if !notificationAuthorized {
            NSApp.activate()
            let granted = try await center.requestAuthorization(options: [.alert, .sound, .badge])
            notificationAuthorized = granted
            guard granted else {
                throw ServiceError.invalid("未授予「通知」权限，请在系统设置 → 通知中开启 AgentBot 通知。")
            }
        }
        let content = UNMutableNotificationContent()
        content.title = title
        if let subtitle { content.subtitle = subtitle }
        content.body = body
        content.sound = .default
        if let botId { content.userInfo = ["botId": botId] }

        let req = UNNotificationRequest(
            identifier: "agentbot-\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        try await center.add(req)
        return "已发送系统通知「\(title)」"
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let botId = response.notification.request.content.userInfo["botId"] as? String
        await MainActor.run {
            if let botId {
                self.onOpenBotFromNotification?(botId)
            }
        }
    }

    private func openTarget(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // 1. 网页或自定义 URL Scheme
        if let url = URL(string: trimmed), let scheme = url.scheme, !scheme.isEmpty, scheme.count > 1 {
            guard NSWorkspace.shared.open(url) else {
                throw ServiceError.invalid("无法打开链接：\(trimmed)")
            }
            return "已打开 \(trimmed)"
        }
        // 2. 文件或目录路径
        let expanded = (trimmed as NSString).expandingTildeInPath
        if FileManager.default.fileExists(atPath: expanded) {
            let url = URL(fileURLWithPath: expanded)
            guard NSWorkspace.shared.open(url) else {
                throw ServiceError.invalid("无法打开路径：\(expanded)")
            }
            return "已打开 \(expanded)"
        }
        // 3. 应用程序名（如 Safari、Notes、Calendar、Reminders）
        let appCandidates = [
            "/Applications/\(trimmed).app",
            "/System/Applications/\(trimmed).app",
            "/System/Applications/Utilities/\(trimmed).app",
            (NSHomeDirectory() as NSString).appendingPathComponent("Applications/\(trimmed).app")
        ]
        if let appPath = appCandidates.first(where: { FileManager.default.fileExists(atPath: $0) }) {
            let url = URL(fileURLWithPath: appPath)
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
            return "已打开应用「\(trimmed)」"
        }
        throw ServiceError.invalid("未找到目标文件、链接或应用：「\(trimmed)」")
    }

    // MARK: - 辅助解析与格式化

    private func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private func require(_ args: [String: String], _ key: String) throws -> String {
        guard let value = nonEmpty(args[key]) else {
            throw ServiceError.invalid("缺少必要参数：\(key)")
        }
        return value
    }

    private func parseBool(_ value: String?) -> Bool {
        guard let lower = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return false }
        return lower == "true" || lower == "1" || lower == "yes"
    }

    private static func priorityLabel(_ value: Int) -> String {
        switch value {
        case 1...4: return "高"
        case 5: return "中"
        case 6...9: return "低"
        default: return "无"
        }
    }

    private static func parsePriority(_ raw: String) -> Int {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "high", "高", "1": return 1
        case "medium", "mid", "中", "5": return 5
        case "low", "低", "9": return 9
        default: return 0
        }
    }

    static func parseDate(_ raw: String) -> Date? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = s.lowercased()
        let cal = Calendar.current
        if lower == "today" || s == "今天" { return cal.startOfDay(for: Date()) }
        if lower == "tomorrow" || s == "明天" {
            return cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: Date()))
        }
        if lower == "yesterday" || s == "昨天" {
            return cal.date(byAdding: .day, value: -1, to: cal.startOfDay(for: Date()))
        }

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = iso.date(from: s) { return d }
        iso.formatOptions = [.withInternetDateTime]
        if let d = iso.date(from: s) { return d }

        let formats = [
            "yyyy-MM-dd HH:mm:ss",
            "yyyy-MM-dd HH:mm",
            "yyyy/MM/dd HH:mm",
            "yyyy-MM-dd",
            "yyyy/MM/dd"
        ]
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        for format in formats {
            formatter.dateFormat = format
            if let d = formatter.date(from: s) { return d }
        }
        return nil
    }

    private static let displayDateTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()

    private static let displayDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    private static let displayTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    private static func escapeAppleScript(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    private static func escapeHTML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    enum ServiceError: LocalizedError {
        case disabled(String)
        case permissionDenied(String, anchor: String)
        case invalid(String)

        var errorDescription: String? {
            switch self {
            case .disabled(let name):
                return "用户在 AgentBot 设置中关闭了「\(name)」能力。"
            case .permissionDenied(let name, _):
                return "未授予 AgentBot 访问「\(name)」的系统权限，请在 AgentBot 设置 → 通用 → 系统权限（或 macOS 系统设置 → 隐私与安全性）中开启。"
            case .invalid(let msg):
                return msg
            }
        }
    }
}
