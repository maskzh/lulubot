import Foundation
import Testing
@testable import LuluBotCore

@Suite("BotSchedule 原生托管定时任务")
struct BotScheduleTests {
    private let helpers = LuluBotHelpers(mcpPath: "/opt/lulubot-mcp", memoryPath: "/opt/ai-memory")

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lulubot-schedule-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeCalendar(timeZoneId: String = "Asia/Shanghai") -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: timeZoneId)!
        return calendar
    }

    private func makeDate(year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int = 0, calendar: Calendar) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second))!
    }

    // MARK: - CronExpression 解析与边界计算

    @Test("CronExpression 支持通配、步长、范围、步长范围、列表与周日 0/7")
    func cronParsingAndMatching() throws {
        let expr1 = try CronExpression("*/15 9-17/2 1,15 * 1-5")
        #expect(expr1.minutes == [0, 15, 30, 45])
        #expect(expr1.hours == [9, 11, 13, 15, 17])
        #expect(expr1.daysOfMonth == [1, 15])
        #expect(expr1.months == Set(1...12))
        #expect(expr1.daysOfWeek == [1, 2, 3, 4, 5])

        let sundayZero = try CronExpression("0 8 * * 0")
        let sundaySeven = try CronExpression("0 8 * * 7")
        #expect(sundayZero.daysOfWeek == [0])
        #expect(sundaySeven.daysOfWeek == [0])

        let calendar = makeCalendar()
        // 2026-12-05 是周六，下一次周日 08:00 应为 2026-12-06 08:00
        let sat = makeDate(year: 2026, month: 12, day: 5, hour: 10, minute: 0, calendar: calendar)
        let expectedSun = makeDate(year: 2026, month: 12, day: 6, hour: 8, minute: 0, calendar: calendar)
        #expect(sundayZero.nextFireDate(after: sat, calendar: calendar) == expectedSun)
        #expect(sundaySeven.nextFireDate(after: sat, calendar: calendar) == expectedSun)
    }

    @Test("CronExpression 跨天、跨月与闰年 2 月 29 日边界")
    func cronCrossDayMonthAndLeapYear() throws {
        let calendar = makeCalendar()

        // 跨天：23:55 之后每天 00:10 -> 次日 00:10
        let daily = try CronExpression("10 0 * * *")
        let lateNight = makeDate(year: 2026, month: 12, day: 4, hour: 23, minute: 55, calendar: calendar)
        #expect(daily.nextFireDate(after: lateNight, calendar: calendar) == makeDate(year: 2026, month: 12, day: 5, hour: 0, minute: 10, calendar: calendar))

        // 跨月：31 号在 4 月不存在，应跳到 5 月 31 日
        let day31 = try CronExpression("0 9 31 * *")
        let apr1 = makeDate(year: 2026, month: 4, day: 1, hour: 0, minute: 0, calendar: calendar)
        #expect(day31.nextFireDate(after: apr1, calendar: calendar) == makeDate(year: 2026, month: 5, day: 31, hour: 9, minute: 0, calendar: calendar))

        // 闰年 2 月 29 日：2026 年不是闰年，应跳到 2028-02-29 09:30
        let leapDay = try CronExpression("30 9 29 2 *")
        let in2026 = makeDate(year: 2026, month: 3, day: 1, hour: 0, minute: 0, calendar: calendar)
        #expect(leapDay.nextFireDate(after: in2026, calendar: calendar) == makeDate(year: 2028, month: 2, day: 29, hour: 9, minute: 30, calendar: calendar))
    }

    @Test("CronExpression 非法表达式返回清晰错误")
    func cronInvalidExpressions() {
        let invalidCases = [
            "",
            "* * * *",
            "* * * * * *",
            "60 * * * *",
            "* 24 * * *",
            "* * 0 * *",
            "* * 32 * *",
            "* * * 13 *",
            "* * * * 8",
            "*/0 * * * *",
            "10-5 * * * *",
            "abc * * * *",
            "1,,2 * * * *"
        ]
        for expr in invalidCases {
            #expect(throws: CronExpression.ParseError.self) {
                _ = try CronExpression(expr)
            }
        }
    }

    // MARK: - BotStore 持久化与 CRUD

    @Test("BotStore 定时任务持久化、按 Bot 查询、更新与删 Bot 级联清理")
    func storePersistenceAndCRUD() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BotStore(rootURL: root)

        let botA = Bot(id: "bot-a", name: "甲", agentId: "codex", workspacePath: root.path)
        let botB = Bot(id: "bot-b", name: "乙", agentId: "codex", workspacePath: root.path)
        try store.upsertBot(botA)
        try store.upsertBot(botB)

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let schedA = BotSchedule(
            id: "sched-a-0001",
            botId: botA.id,
            name: "晨报",
            kind: .cron(expression: "0 9 * * *"),
            prompt: "汇总今日待办",
            createdAt: now,
            nextFireAt: now.addingTimeInterval(3600)
        )
        let schedB = BotSchedule(
            id: "sched-b-0002",
            botId: botB.id,
            name: "巡检",
            kind: .once(fireAt: now.addingTimeInterval(600)),
            prompt: "检查服务状态",
            createdAt: now.addingTimeInterval(10),
            nextFireAt: now.addingTimeInterval(600)
        )
        try store.upsertSchedule(schedA)
        try store.upsertSchedule(schedB)

        #expect(FileManager.default.fileExists(atPath: store.schedulesFileURL.path))
        #expect(store.loadSchedules().count == 2)
        #expect(store.schedules(for: botA.id) == [schedA])
        #expect(store.schedules(for: botB.id) == [schedB])

        let updated = try store.updateSchedule(id: schedA.id) {
            $0.enabled = false
            $0.nextFireAt = nil
            $0.lastStatus = .failed(message: "agent offline")
        }
        #expect(updated?.enabled == false)
        #expect(store.schedule(id: schedA.id)?.lastStatus == .failed(message: "agent offline"))

        // 删除 botA 时自动清理其定时任务，保留 botB 的任务
        try store.deleteBot(id: botA.id)
        #expect(store.schedule(id: schedA.id) == nil)
        #expect(store.schedules(for: botB.id).count == 1)

        #expect(try store.deleteSchedule(id: schedB.id) == true)
        #expect(try store.deleteSchedule(id: schedB.id) == false)
        #expect(store.loadSchedules().isEmpty)
    }

    // MARK: - BotCollaboration MCP 工具与权限隔离

    @Test("BotCollaboration 4 个 schedule_* 工具完整行为与跨 Bot 权限隔离")
    func collaborationScheduleToolsAndIsolation() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BotStore(rootURL: root)
        let dispatcher = BotDispatcher(store: store, helpers: helpers)

        let botA = Bot(id: "bot-a", name: "鹿鹿", agentId: "codex", workspacePath: root.path)
        let botB = Bot(id: "bot-b", name: "值班员", agentId: "codex", workspacePath: root.path)
        try store.upsertBot(botA)
        try store.upsertBot(botB)

        let collabA = BotCollaboration(dispatcher: dispatcher, caller: botA)
        let collabB = BotCollaboration(dispatcher: dispatcher, caller: botB)

        let calendar = makeCalendar()
        let now = makeDate(year: 2026, month: 12, day: 4, hour: 12, minute: 0, calendar: calendar)

        // 1. 参数校验：三选一冲突或缺失
        #expect(throws: BotCollaboration.Failure.self) {
            _ = try collabA.scheduleCreate(name: "坏任务", prompt: "test", cron: nil, delaySeconds: nil, fireAt: nil, now: now, calendar: calendar)
        }
        #expect(throws: BotCollaboration.Failure.self) {
            _ = try collabA.scheduleCreate(name: "坏任务", prompt: "test", cron: "0 9 * * *", delaySeconds: 60, fireAt: nil, now: now, calendar: calendar)
        }

        // 2. 创建 cron 与 delay_seconds 两种任务
        let createCronOut = try collabA.scheduleCreate(
            name: "工作日早报",
            prompt: "整理日程",
            cron: "0 9 * * 1-5",
            maxRuns: 5,
            now: now,
            calendar: calendar
        )
        #expect(createCronOut.contains("工作日早报"))
        #expect(createCronOut.contains("cron: 0 9 * * 1-5"))

        _ = try collabA.scheduleCreate(
            name: "十分钟提醒",
            prompt: "提醒喝水",
            delaySeconds: 600,
            now: now,
            calendar: calendar
        )

        let allA = store.schedules(for: botA.id)
        #expect(allA.count == 2)
        let cronSchedule = try #require(allA.first { $0.name == "工作日早报" })
        #expect(cronSchedule.id.hasPrefix("sched-"))
        #expect(cronSchedule.maxRuns == 5)
        #expect(cronSchedule.nextFireAt == makeDate(year: 2026, month: 12, day: 7, hour: 9, minute: 0, calendar: calendar))

        // 3. 列表查询（包含/排除已暂停）
        let listBeforePause = collabA.scheduleList(includeDisabled: true)
        #expect(listBeforePause.contains("工作日早报"))
        #expect(listBeforePause.contains("十分钟提醒"))

        // 4. 更新：暂停 -> 不再出现在 include_disabled=false；重新启用时重算 nextFireAt
        _ = try collabA.scheduleUpdate(id: cronSchedule.id, enabled: false, now: now, calendar: calendar)
        #expect(store.schedule(id: cronSchedule.id)?.enabled == false)
        #expect(store.schedule(id: cronSchedule.id)?.nextFireAt == nil)
        let listEnabledOnly = collabA.scheduleList(includeDisabled: false)
        #expect(!listEnabledOnly.contains("工作日早报"))
        #expect(listEnabledOnly.contains("十分钟提醒"))

        let later = makeDate(year: 2026, month: 12, day: 7, hour: 10, minute: 0, calendar: calendar)
        _ = try collabA.scheduleUpdate(id: cronSchedule.id, cron: "30 8 * * *", enabled: true, now: later, calendar: calendar)
        let resumed = try #require(store.schedule(id: cronSchedule.id))
        #expect(resumed.enabled == true)
        #expect(resumed.nextFireAt == makeDate(year: 2026, month: 12, day: 8, hour: 8, minute: 30, calendar: calendar))

        // 5. 跨 Bot 权限隔离：botB 不能查看、修改或删除 botA 的任务
        #expect(collabB.scheduleList().contains("还没有定时任务"))
        #expect(throws: BotCollaboration.Failure.self) {
            _ = try collabB.scheduleUpdate(id: cronSchedule.id, name: "被篡改", now: later, calendar: calendar)
        }
        #expect(throws: BotCollaboration.Failure.self) {
            _ = try collabB.scheduleDelete(id: cronSchedule.id)
        }
        #expect(store.schedule(id: cronSchedule.id)?.name == "工作日早报")

        // 6. 自己删除成功
        let deleteOut = try collabA.scheduleDelete(id: cronSchedule.id)
        #expect(deleteOut.contains("已删除"))
        #expect(store.schedule(id: cronSchedule.id) == nil)
    }

    // MARK: - 到期判定、一次性与 maxRuns 自动暂停、手动立即执行

    @Test("调度到期判定、一次性自动暂停、maxRuns 自动暂停与手动立即执行")
    func dueEvaluationAndAutoPause() {
        let calendar = makeCalendar()
        let t0 = makeDate(year: 2026, month: 12, day: 4, hour: 9, minute: 0, calendar: calendar)

        // 1. 一次性任务到期触发后自动暂停
        var once = BotSchedule(
            id: "sched-once-1111",
            botId: "bot-a",
            name: "开会提醒",
            kind: .once(fireAt: t0),
            prompt: "提醒开会",
            enabled: true,
            createdAt: t0.addingTimeInterval(-300),
            nextFireAt: t0
        )
        #expect(!once.isDue(at: t0.addingTimeInterval(-1)))
        #expect(once.isDue(at: t0))
        once.advanceOnFire(at: t0, calendar: calendar)
        #expect(once.enabled == false)
        #expect(once.nextFireAt == nil)
        #expect(once.fireCount == 1)
        #expect(once.lastFiredAt == t0)
        #expect(once.lastStatus == .triggered)

        // 2. 带 maxRuns=2 的 cron 任务：第 1 次后继续排期，第 2 次后自动暂停
        var limited = BotSchedule(
            id: "sched-limit-2222",
            botId: "bot-a",
            name: "整点播报",
            kind: .cron(expression: "0 * * * *"),
            prompt: "整点播报",
            enabled: true,
            createdAt: t0.addingTimeInterval(-60),
            nextFireAt: t0,
            maxRuns: 2
        )
        limited.advanceOnFire(at: t0, calendar: calendar)
        #expect(limited.enabled == true)
        #expect(limited.fireCount == 1)
        let t1 = makeDate(year: 2026, month: 12, day: 4, hour: 10, minute: 0, calendar: calendar)
        #expect(limited.nextFireAt == t1)

        // 手动立即执行不改变 nextFireAt 与 enabled
        let manualTime = makeDate(year: 2026, month: 12, day: 4, hour: 9, minute: 30, calendar: calendar)
        var manualCopy = limited
        manualCopy.recordManualRun(at: manualTime)
        #expect(manualCopy.nextFireAt == t1)
        #expect(manualCopy.enabled == true)
        #expect(manualCopy.fireCount == 2)
        #expect(manualCopy.lastFiredAt == manualTime)

        // 第 2 次定时触发达到 maxRuns -> 自动暂停
        limited.advanceOnFire(at: t1, calendar: calendar)
        #expect(limited.enabled == false)
        #expect(limited.nextFireAt == nil)
        #expect(limited.fireCount == 2)

        // 3. 触发消息格式
        let message = BotSchedule.formatTriggerMessage(for: once)
        #expect(message.contains("[lulubot-schedule id=sched-once-1111 name=开会提醒]"))
        #expect(message.contains("提醒开会"))
        #expect(message.contains(#"label: "定时任务 · 开会提醒""#))
    }
}
