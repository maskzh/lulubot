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

        // 2. 创建 cron 与 delay_seconds 两种任务（验证 session_mode 默认值与显式覆盖、非法值拦截）
        #expect(throws: BotCollaboration.Failure.self) {
            _ = try collabA.scheduleCreate(
                name: "非法模式",
                prompt: "test",
                cron: "0 9 * * *",
                sessionMode: "invalid",
                now: now,
                calendar: calendar
            )
        }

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
        #expect(createCronOut.contains("session_mode: isolated（独立后台会话）"))

        let createOnceOut = try collabA.scheduleCreate(
            name: "十分钟提醒",
            prompt: "提醒喝水",
            delaySeconds: 600,
            now: now,
            calendar: calendar
        )
        #expect(createOnceOut.contains("session_mode: main（主会话）"))

        let allA = store.schedules(for: botA.id)
        #expect(allA.count == 2)
        let cronSchedule = try #require(allA.first { $0.name == "工作日早报" })
        let onceSchedule = try #require(allA.first { $0.name == "十分钟提醒" })
        #expect(cronSchedule.id.hasPrefix("sched-"))
        #expect(cronSchedule.sessionMode == .isolated)
        #expect(onceSchedule.sessionMode == .main)
        #expect(cronSchedule.maxRuns == 5)
        #expect(cronSchedule.nextFireAt == makeDate(year: 2026, month: 12, day: 7, hour: 9, minute: 0, calendar: calendar))

        // 3. 列表查询（包含/排除已暂停、按 id 查详情含完整 prompt、includePrompt 全量附带、展示会话模式）
        let listBeforePause = try collabA.scheduleList(includeDisabled: true)
        #expect(listBeforePause.contains("工作日早报"))
        #expect(listBeforePause.contains("独立会话"))
        #expect(listBeforePause.contains("十分钟提醒"))
        #expect(listBeforePause.contains("主会话"))
        #expect(!listBeforePause.contains("整理日程"))

        let listWithPrompts = try collabA.scheduleList(includeDisabled: true, includePrompt: true)
        #expect(listWithPrompts.contains("整理日程"))
        #expect(listWithPrompts.contains("提醒喝水"))

        let singleDetail = try collabA.scheduleList(id: cronSchedule.id)
        #expect(singleDetail.contains("- id: \(cronSchedule.id)"))
        #expect(singleDetail.contains("- name: 工作日早报"))
        #expect(singleDetail.contains("- session_mode: isolated（独立后台会话）"))
        #expect(singleDetail.contains("- prompt:\n整理日程"))

        // 4. 更新：暂停 -> 不再出现在 include_disabled=false；重新启用时重算 nextFireAt 且保留原 sessionMode
        _ = try collabA.scheduleUpdate(id: cronSchedule.id, enabled: false, now: now, calendar: calendar)
        #expect(store.schedule(id: cronSchedule.id)?.sessionMode == .isolated)
        #expect(store.schedule(id: cronSchedule.id)?.enabled == false)
        #expect(store.schedule(id: cronSchedule.id)?.nextFireAt == nil)
        let listEnabledOnly = try collabA.scheduleList(includeDisabled: false)
        #expect(!listEnabledOnly.contains("工作日早报"))
        #expect(listEnabledOnly.contains("十分钟提醒"))

        let later = makeDate(year: 2026, month: 12, day: 7, hour: 10, minute: 0, calendar: calendar)
        _ = try collabA.scheduleUpdate(id: cronSchedule.id, cron: "30 8 * * *", enabled: true, now: later, calendar: calendar)
        let resumed = try #require(store.schedule(id: cronSchedule.id))
        #expect(resumed.enabled == true)
        #expect(resumed.sessionMode == .isolated)
        #expect(resumed.nextFireAt == makeDate(year: 2026, month: 12, day: 8, hour: 8, minute: 30, calendar: calendar))

        // 5. 跨 Bot 权限隔离：botB 不能查看、修改或删除 botA 的任务
        #expect(try collabB.scheduleList().contains("还没有定时任务"))
        #expect(throws: BotCollaboration.Failure.self) {
            _ = try collabB.scheduleList(id: cronSchedule.id)
        }
        #expect(throws: BotCollaboration.Failure.self) {
            _ = try collabA.scheduleList(id: "sched-not-exist")
        }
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

        // 3. 触发消息格式（全量不含冗余样板说明，短提醒仅一行）
        let fullMessage = BotSchedule.formatTriggerMessage(for: once)
        #expect(fullMessage == "[lulubot-schedule id=sched-once-1111 name=开会提醒]\n提醒开会")
        #expect(!fullMessage.contains("无须调用 reply"))
        #expect(!fullMessage.contains("label:"))

        let shortMessage = BotSchedule.formatTriggerMessage(for: once, includePrompt: false)
        #expect(shortMessage == "[lulubot-schedule id=sched-once-1111 name=开会提醒] 定时触发，按本会话此前定义执行（若已被压缩遗忘可调 schedule_list 核对）。")
        #expect(!shortMessage.contains("\n"))
    }

    // MARK: - 同会话提示词去重与瘦身

    @Test("SchedulePromptTracker：首次全量、同会话二次短 tick、改名改 prompt 重发全量、会话重置/切换 Agent 重发全量")
    func schedulePromptTrackerLifecycle() {
        var tracker = SchedulePromptTracker()
        var bot = Bot(id: "bot-a", name: "鹿鹿", agentId: "codex", workspacePath: "/tmp/bot-a", sessionId: "sess-1")
        var schedule = BotSchedule(
            id: "sched-daily-0001",
            botId: bot.id,
            name: "晨报",
            kind: .cron(expression: "0 9 * * *"),
            prompt: "汇总今日待办与会议"
        )

        // 1. 首次触发下发完整 prompt（未 markDelivered 前保持全量，避免失败后误切短 tick）
        let firstMsg = tracker.triggerMessage(for: schedule, bot: bot)
        #expect(firstMsg == "[lulubot-schedule id=sched-daily-0001 name=晨报]\n汇总今日待办与会议")
        #expect(tracker.shouldSendFullPrompt(for: schedule, bot: bot))

        let gen0 = tracker.generation(for: bot.id, sessionMode: schedule.sessionMode)
        tracker.markDelivered(for: schedule, bot: bot, expectedGeneration: gen0)

        // 2. 同会话二次触发仅发一行短 tick
        #expect(!tracker.shouldSendFullPrompt(for: schedule, bot: bot))
        let secondMsg = tracker.triggerMessage(for: schedule, bot: bot)
        #expect(secondMsg == "[lulubot-schedule id=sched-daily-0001 name=晨报] 定时触发，按本会话此前定义执行（若已被压缩遗忘可调 schedule_list 核对）。")

        // 3. 修改 prompt 后重发全量，成功后恢复短 tick
        schedule.prompt = "汇总今日待办、会议与告警"
        #expect(tracker.shouldSendFullPrompt(for: schedule, bot: bot))
        #expect(tracker.triggerMessage(for: schedule, bot: bot) == "[lulubot-schedule id=sched-daily-0001 name=晨报]\n汇总今日待办、会议与告警")
        tracker.markDelivered(for: schedule, bot: bot, expectedGeneration: tracker.generation(for: bot.id, sessionMode: schedule.sessionMode))
        #expect(!tracker.shouldSendFullPrompt(for: schedule, bot: bot))

        // 4. 修改 name 后重发全量，成功后恢复短 tick
        schedule.name = "每日晨报"
        #expect(tracker.shouldSendFullPrompt(for: schedule, bot: bot))
        #expect(tracker.triggerMessage(for: schedule, bot: bot) == "[lulubot-schedule id=sched-daily-0001 name=每日晨报]\n汇总今日待办、会议与告警")
        tracker.markDelivered(for: schedule, bot: bot, expectedGeneration: tracker.generation(for: bot.id, sessionMode: schedule.sessionMode))
        #expect(!tracker.shouldSendFullPrompt(for: schedule, bot: bot))

        // 5. 手动 clear（重置会话/重启终端）后重发全量，且在途旧 generation 的 markDelivered 被忽略
        let staleGen = tracker.generation(for: bot.id, sessionMode: schedule.sessionMode)
        tracker.clear(botId: bot.id, sessionMode: schedule.sessionMode)
        tracker.markDelivered(for: schedule, bot: bot, expectedGeneration: staleGen)
        #expect(tracker.shouldSendFullPrompt(for: schedule, bot: bot))
        tracker.markDelivered(for: schedule, bot: bot, expectedGeneration: tracker.generation(for: bot.id, sessionMode: schedule.sessionMode))
        #expect(!tracker.shouldSendFullPrompt(for: schedule, bot: bot))

        // 6. 按 (botId, sessionMode) 隔离：主会话重置只影响 main，不影响 isolated；反之亦然
        let mainSchedule = BotSchedule(
            id: "sched-once-0002",
            botId: bot.id,
            name: "提醒开会",
            kind: .once(fireAt: Date()),
            prompt: "提醒开会"
        )
        #expect(mainSchedule.sessionMode == .main)
        #expect(schedule.sessionMode == .isolated)
        tracker.markDelivered(for: mainSchedule, bot: bot, expectedGeneration: tracker.generation(for: bot.id, sessionMode: .main))
        #expect(!tracker.shouldSendFullPrompt(for: mainSchedule, bot: bot))
        #expect(!tracker.shouldSendFullPrompt(for: schedule, bot: bot))

        // 主会话轮换 sessionId + 仅清 main：main 需重发全量，isolated 仍保持短 tick
        bot.sessionId = "sess-2"
        tracker.clear(botId: bot.id, sessionMode: .main)
        #expect(tracker.shouldSendFullPrompt(for: mainSchedule, bot: bot))
        #expect(!tracker.shouldSendFullPrompt(for: schedule, bot: bot))

        // 恢复 main 后再仅清 isolated：isolated 需重发全量，main 仍保持短 tick
        tracker.markDelivered(for: mainSchedule, bot: bot, expectedGeneration: tracker.generation(for: bot.id, sessionMode: .main))
        tracker.clear(botId: bot.id, sessionMode: .isolated)
        #expect(!tracker.shouldSendFullPrompt(for: mainSchedule, bot: bot))
        #expect(tracker.shouldSendFullPrompt(for: schedule, bot: bot))

        // 7. 切换 Agent 后通过 sync 两种模式同时失效并重发全量
        tracker.markDelivered(for: schedule, bot: bot, expectedGeneration: tracker.generation(for: bot.id, sessionMode: .isolated))
        bot.agentId = "claude-code"
        tracker.sync(bots: [bot])
        #expect(tracker.shouldSendFullPrompt(for: mainSchedule, bot: bot))
        #expect(tracker.shouldSendFullPrompt(for: schedule, bot: bot))
    }

    @Test("BotSchedule sessionMode 默认值与旧 JSON 缺失字段容错解码")
    func sessionModeDefaultsAndLegacyDecoding() throws {
        let legacyCronJSON = Data("""
        {
          "id": "sched-legacy-cron",
          "botId": "bot-a",
          "name": "旧周期任务",
          "kind": { "type": "cron", "expression": "0 9 * * *" },
          "prompt": "早报"
        }
        """.utf8)
        let legacyOnceJSON = Data("""
        {
          "id": "sched-legacy-once",
          "botId": "bot-a",
          "name": "旧一次任务",
          "kind": { "type": "once", "fireAt": 1800000000 },
          "prompt": "提醒"
        }
        """.utf8)
        let decoder = JSONDecoder()
        let decodedCron = try decoder.decode(BotSchedule.self, from: legacyCronJSON)
        let decodedOnce = try decoder.decode(BotSchedule.self, from: legacyOnceJSON)
        #expect(decodedCron.sessionMode == .isolated)
        #expect(decodedOnce.sessionMode == .main)
    }

    @Test("定时任务独立后台会话派生、路由与防主会话误恢复")
    func isolatedScheduleSessionDerivationAndRouting() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BotStore(rootURL: root)
        try store.bootstrap()
        let dispatcher = BotDispatcher(store: store, helpers: helpers)

        var bot = Bot(id: "bot-a", name: "鹿鹿", agentId: ExternalAgent.agy.id, workspacePath: root.path, herdrSessionName: "bot-lulu")
        bot.hasConversation = true

        // 1. 派生独立后台会话：同 botId / cwd / memoryNamespace，独立 herdrSessionName 与固定 UUID
        let schedSession = bot.scheduleSession(hasConversation: false)
        #expect(schedSession.id == bot.id)
        #expect(schedSession.workspacePath == bot.workspacePath)
        #expect(schedSession.memoryNamespace == bot.memoryNamespace)
        #expect(schedSession.herdrSessionName == "bot-lulu-sched")
        #expect(UUID(uuidString: schedSession.effectiveSessionId) != nil)
        #expect(schedSession.effectiveSessionId != bot.effectiveSessionId)
        #expect(schedSession.effectiveSessionId != bot.groupSession(groupId: "abcdef", hasConversation: false).effectiveSessionId)
        #expect(schedSession.effectiveSessionId == bot.scheduleSession(hasConversation: true).effectiveSessionId)

        // 2. targetSession 按 sessionMode 路由，并根据 agent-sessions.json 判断 hasConversation
        let cronSchedule = BotSchedule(id: "s1", botId: bot.id, name: "早报", kind: .cron(expression: "0 9 * * *"), prompt: "p")
        let onceSchedule = BotSchedule(id: "s2", botId: bot.id, name: "提醒", kind: .once(fireAt: Date()), prompt: "p")

        let mainTarget = dispatcher.targetSession(for: onceSchedule, of: bot)
        #expect(mainTarget.herdrSessionName == "bot-lulu")

        let isolatedBeforeRecord = dispatcher.targetSession(for: cronSchedule, of: bot)
        #expect(isolatedBeforeRecord.herdrSessionName == "bot-lulu-sched")
        #expect(!isolatedBeforeRecord.hasConversation)

        try store.recordAgentSession(terminal: "bot-lulu-sched", conversationId: "sched-conv-1")
        let isolatedAfterRecord = dispatcher.targetSession(for: cronSchedule, of: bot)
        #expect(isolatedAfterRecord.herdrSessionName == "bot-lulu-sched")
        #expect(isolatedAfterRecord.hasConversation)

        // 3. 主会话未记下 conversationId 但同目录已有定时任务后台会话时，agy/Codex 不误恢复到定时后台会话
        let mainLaunch = BotDispatcher.resolvedLaunch(bot: bot, integration: .agy, sessions: store.loadAgentSessions())
        #expect(!mainLaunch.bot.hasConversation && mainLaunch.conversationId == nil)
    }

    @Test("BotInstructions 托管块完整涵盖定时任务触发约定、会话模式与 schedule_list 核对提示")
    func instructionsCoverScheduleRules() {
        let bot = Bot(id: "bot-a", name: "鹿鹿", agentId: "codex", workspacePath: "/tmp/bot-a")
        let rendered = BotInstructions.render(BotInstructions.defaultTemplate, for: bot)
        #expect(rendered.contains("无须调用 `reply`"))
        #expect(rendered.contains(#"label: "定时任务 · <name>""#))
        #expect(rendered.contains("无事可报时保持静默"))
        #expect(rendered.contains("schedule_list"))
        #expect(rendered.contains("独立后台会话"))
        #expect(rendered.contains("session_mode"))
    }

    // MARK: - 异常提醒去重与 -sched 会话状态跃迁

    @Test("ScheduleAlertTracker 对定时任务连续同错去重，错误变化或恢复后重新提醒")
    func scheduleDeliveryFailureDeduplication() {
        var tracker = ScheduleAlertTracker()

        // 首次失败通知，连续同错（含首尾空白）去重
        let firstFailure = tracker.recordDeliveryFailure(scheduleId: "s1", message: "连接超时")
        let sameFailure = tracker.recordDeliveryFailure(scheduleId: "s1", message: "连接超时")
        let sameFailureWithWhitespace = tracker.recordDeliveryFailure(scheduleId: "s1", message: "  连接超时 \n")
        #expect(firstFailure)
        #expect(!sameFailure)
        #expect(!sameFailureWithWhitespace)

        // 其他任务互不干扰
        let otherScheduleFailure = tracker.recordDeliveryFailure(scheduleId: "s2", message: "连接超时")
        #expect(otherScheduleFailure)

        // 错误信息变化重新通知，再次同错继续抑制
        let changedFailure = tracker.recordDeliveryFailure(scheduleId: "s1", message: "鉴权失败")
        let repeatedChangedFailure = tracker.recordDeliveryFailure(scheduleId: "s1", message: "鉴权失败")
        #expect(changedFailure)
        #expect(!repeatedChangedFailure)

        // 投递成功恢复后，再次遇到同一错误重新通知
        tracker.recordDeliverySuccess(scheduleId: "s1")
        let afterRecovery = tracker.recordDeliveryFailure(scheduleId: "s1", message: "鉴权失败")
        #expect(afterRecovery)

        // 删除任务清除去重状态
        tracker.remove(scheduleId: "s1")
        let afterRemove = tracker.recordDeliveryFailure(scheduleId: "s1", message: "鉴权失败")
        #expect(afterRemove)
    }

    @Test("ScheduleAlertTracker 仅在 -sched 跃迁为 blocked 或 error 时触发提醒")
    func scheduleSessionAlertTransitions() {
        let idle = BotRuntimeStatus(state: .idle)
        let working = BotRuntimeStatus(state: .working, message: "执行巡检")
        let running = BotRuntimeStatus(state: .running)
        let offline = BotRuntimeStatus(state: .offline)
        let blankError = BotRuntimeStatus(state: .idle, errorMessage: "   ")
        let prompt = BotBlockedPrompt(kind: .permission, message: "需要批准执行命令")
        let blocked = BotRuntimeStatus(state: .blocked, blocked: prompt)
        let blocked2 = BotRuntimeStatus(state: .blocked, blocked: BotBlockedPrompt(kind: .question, message: "其他问题"))
        let error1 = BotRuntimeStatus(state: .idle, errorMessage: "用量耗尽")
        let error2 = BotRuntimeStatus(state: .idle, errorMessage: "  鉴权失败  ")

        // 正常状态及空白错误信息均不打扰
        #expect(ScheduleAlertTracker.sessionAlertTransition(from: nil, to: idle) == nil)
        #expect(ScheduleAlertTracker.sessionAlertTransition(from: idle, to: working) == nil)
        #expect(ScheduleAlertTracker.sessionAlertTransition(from: working, to: running) == nil)
        #expect(ScheduleAlertTracker.sessionAlertTransition(from: running, to: idle) == nil)
        #expect(ScheduleAlertTracker.sessionAlertTransition(from: idle, to: offline) == nil)
        #expect(ScheduleAlertTracker.sessionAlertTransition(from: idle, to: blankError) == nil)

        // 非 blocked -> blocked 触发提醒；持续 blocked 不重复；恢复后再次 blocked 重新提醒
        #expect(ScheduleAlertTracker.sessionAlertTransition(from: nil, to: blocked) == .blocked(prompt))
        #expect(ScheduleAlertTracker.sessionAlertTransition(from: working, to: blocked) == .blocked(prompt))
        #expect(ScheduleAlertTracker.sessionAlertTransition(from: blocked, to: blocked) == nil)
        #expect(ScheduleAlertTracker.sessionAlertTransition(from: blocked, to: blocked2) == nil)
        #expect(ScheduleAlertTracker.sessionAlertTransition(from: blocked, to: idle) == nil)
        #expect(ScheduleAlertTracker.sessionAlertTransition(from: idle, to: blocked) == .blocked(prompt))

        // 非 error -> error 触发提醒；持续 error 不重复；恢复后再次 error 重新提醒
        #expect(ScheduleAlertTracker.sessionAlertTransition(from: nil, to: error1) == .error("用量耗尽"))
        #expect(ScheduleAlertTracker.sessionAlertTransition(from: working, to: error1) == .error("用量耗尽"))
        #expect(ScheduleAlertTracker.sessionAlertTransition(from: error1, to: error1) == nil)
        #expect(ScheduleAlertTracker.sessionAlertTransition(from: error1, to: error2) == nil)
        #expect(ScheduleAlertTracker.sessionAlertTransition(from: error1, to: idle) == nil)
        #expect(ScheduleAlertTracker.sessionAlertTransition(from: idle, to: error2) == .error("鉴权失败"))
    }
}
