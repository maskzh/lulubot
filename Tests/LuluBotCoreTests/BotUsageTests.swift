import Foundation
import Testing
@testable import LuluBotCore

@Suite("BotUsage 解析与 Claude statusLine 注入")
struct BotUsageTests {
    private static let sampleAgyJSON = """
    {
      "command": {
        "data": {
          "groups": [
            {
              "name": "gemini",
              "description": "Gemini 3 Pro / Gemini 3 Flash",
              "buckets": [
                { "window": "5h", "remaining_fraction": 0.72 },
                { "window": "weekly", "remaining_fraction": 0.4 }
              ]
            },
            {
              "name": "third_party",
              "description": "Claude Opus 4.6 / GPT-5.4",
              "buckets": [
                { "window": "5h", "remaining_fraction": 0.15 },
                { "window": "weekly", "remaining_fraction": 0.996 }
              ]
            }
          ]
        }
      }
    }
    """

    @Test("agy usage --json：按模型名匹配 Gemini 与 3P Claude/GPT 分组并换算已用百分比")
    func parseAgyUsageMatchesGroups() throws {
        let data = Data(Self.sampleAgyJSON.utf8)

        let defaultGemini = try #require(BotUsage.parseAgyUsage(data: data, modelName: nil))
        #expect(defaultGemini.contextUsedPercent == nil)
        #expect(defaultGemini.fiveHourUsedPercent == 28)
        #expect(defaultGemini.sevenDayUsedPercent == 60)

        let byDescription = try #require(BotUsage.parseAgyUsage(data: data, modelName: "GPT-5.4"))
        #expect(byDescription.fiveHourUsedPercent == 85)
        #expect(byDescription.sevenDayUsedPercent == 0)

        let byFamilyFallback = try #require(BotUsage.parseAgyUsage(data: data, modelName: "claude-sonnet-4-6"))
        #expect(byFamilyFallback.fiveHourUsedPercent == 85)
        #expect(byFamilyFallback.sevenDayUsedPercent == 0)
    }

    @Test("agy usage --json：边界钳制 0...100，空分组或无有效窗口返回 nil")
    func parseAgyUsageClampsAndRejectsEmpty() throws {
        let clampedJSON = """
        {
          "command": {
            "data": {
              "groups": [
                {
                  "name": "gemini",
                  "description": "Gemini",
                  "buckets": [
                    { "window": "5h", "remaining_fraction": -0.2 },
                    { "window": "weekly", "remaining_fraction": 1.3 }
                  ]
                }
              ]
            }
          }
        }
        """
        let clamped = try #require(BotUsage.parseAgyUsage(data: Data(clampedJSON.utf8), modelName: nil))
        #expect(clamped.fiveHourUsedPercent == 100)
        #expect(clamped.sevenDayUsedPercent == 0)

        #expect(BotUsage.parseAgyUsage(data: Data("{}".utf8), modelName: nil) == nil)
        #expect(BotUsage.parseAgyUsage(data: Data("not-json".utf8), modelName: nil) == nil)
    }

    @Test("Claude Code statusLine：完整、部分与空载荷解析及 merging 合并")
    func parseClaudeStatusLineAndMerge() throws {
        let fullJSON = """
        {
          "context_window": { "used_percentage": 42.6 },
          "rate_limits": {
            "five_hour": { "used_percentage": 18 },
            "seven_day": { "used_percentage": 105.4 }
          }
        }
        """
        let full = try #require(BotUsage.parseClaudeStatusLine(data: Data(fullJSON.utf8)))
        #expect(full.contextUsedPercent == 43)
        #expect(full.fiveHourUsedPercent == 18)
        #expect(full.sevenDayUsedPercent == 100)

        let partialJSON = """
        {
          "context_window": { "used_percentage": 55 }
        }
        """
        let partial = try #require(BotUsage.parseClaudeStatusLine(data: Data(partialJSON.utf8)))
        #expect(partial.contextUsedPercent == 55)
        #expect(partial.fiveHourUsedPercent == nil)
        #expect(partial.sevenDayUsedPercent == nil)

        let t1 = Date(timeIntervalSince1970: 1000)
        let t2 = Date(timeIntervalSince1970: 2000)
        let merged = BotUsage(contextUsedPercent: 43, fiveHourUsedPercent: 18, sevenDayUsedPercent: 60, updatedAt: t1)
            .merging(BotUsage(contextUsedPercent: 55, fiveHourUsedPercent: nil, sevenDayUsedPercent: nil, updatedAt: t2))
        #expect(merged.contextUsedPercent == 55)
        #expect(merged.fiveHourUsedPercent == 18)
        #expect(merged.sevenDayUsedPercent == 60)
        #expect(merged.updatedAt == t2)

        #expect(BotUsage.parseClaudeStatusLine(data: Data("{}".utf8)) == nil)
        #expect(BotUsage.parseClaudeStatusLine(data: Data("invalid".utf8)) == nil)
    }

    @Test("agy usage --json：解析 reset_time（含小数秒、标准 ISO 8601 与空字符串）")
    func parseAgyUsageResetTime() throws {
        let json = """
        {
          "command": {
            "data": {
              "groups": [
                {
                  "name": "gemini",
                  "description": "Gemini 3 Pro",
                  "buckets": [
                    { "window": "5h", "remaining_fraction": 0.6, "reset_time": "2026-12-10T03:30:00Z" },
                    { "window": "weekly", "remaining_fraction": 0.25, "reset_time": "2026-12-15T12:00:00.500Z" }
                  ]
                },
                {
                  "name": "third_party",
                  "description": "Claude Opus 4.6",
                  "buckets": [
                    { "window": "5h", "remaining_fraction": 1.0, "reset_time": "" },
                    { "window": "weekly", "remaining_fraction": 0.5, "reset_time": "   " }
                  ]
                }
              ]
            }
          }
        }
        """
        let data = Data(json.utf8)

        let gemini = try #require(BotUsage.parseAgyUsage(data: data, modelName: "Gemini"))
        #expect(gemini.fiveHourUsedPercent == 40)
        #expect(gemini.sevenDayUsedPercent == 75)
        let expectedFiveHour = ISO8601DateFormatter().date(from: "2026-12-10T03:30:00Z")
        let fracFormatter = ISO8601DateFormatter()
        fracFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let expectedSevenDay = fracFormatter.date(from: "2026-12-15T12:00:00.500Z")
        #expect(gemini.fiveHourResetsAt == expectedFiveHour)
        #expect(gemini.sevenDayResetsAt == expectedSevenDay)

        let claude = try #require(BotUsage.parseAgyUsage(data: data, modelName: "Claude"))
        #expect(claude.fiveHourUsedPercent == 0)
        #expect(claude.fiveHourResetsAt == nil)
        #expect(claude.sevenDayUsedPercent == 50)
        #expect(claude.sevenDayResetsAt == nil)
    }

    @Test("Claude Code statusLine：解析 Unix 时间戳与 ISO 8601 resets_at 及 merging 重置时间规则")
    func parseClaudeStatusLineResetsAtAndMerging() throws {
        let unixJSON = """
        {
          "context_window": { "used_percentage": 30 },
          "rate_limits": {
            "five_hour": { "used_percentage": 22, "resets_at": 1796850000 },
            "seven_day": { "used_percentage": 64, "resets_at": 1797200000.5 }
          }
        }
        """
        let fromUnix = try #require(BotUsage.parseClaudeStatusLine(data: Data(unixJSON.utf8)))
        #expect(fromUnix.fiveHourUsedPercent == 22)
        #expect(fromUnix.fiveHourResetsAt == Date(timeIntervalSince1970: 1_796_850_000))
        #expect(fromUnix.sevenDayUsedPercent == 64)
        #expect(fromUnix.sevenDayResetsAt == Date(timeIntervalSince1970: 1_797_200_000.5))

        let isoJSON = """
        {
          "rate_limits": {
            "five_hour": { "used_percentage": 10, "resets_at": "2026-12-10T04:00:00Z" },
            "seven_day": { "used_percentage": 50, "resets_at": "2026-12-16T08:30:00.250Z" }
          }
        }
        """
        let fromISO = try #require(BotUsage.parseClaudeStatusLine(data: Data(isoJSON.utf8)))
        #expect(fromISO.fiveHourResetsAt == ISO8601DateFormatter().date(from: "2026-12-10T04:00:00Z"))
        let fracFormatter = ISO8601DateFormatter()
        fracFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        #expect(fromISO.sevenDayResetsAt == fracFormatter.date(from: "2026-12-16T08:30:00.250Z"))

        // 仅上报 context 时保留旧的 5h / 7d 百分比与重置时间
        let ctxOnly = BotUsage(contextUsedPercent: 45, updatedAt: Date(timeIntervalSince1970: 3000))
        let kept = fromUnix.merging(ctxOnly)
        #expect(kept.contextUsedPercent == 45)
        #expect(kept.fiveHourUsedPercent == 22)
        #expect(kept.fiveHourResetsAt == fromUnix.fiveHourResetsAt)
        #expect(kept.sevenDayUsedPercent == 64)
        #expect(kept.sevenDayResetsAt == fromUnix.sevenDayResetsAt)

        // 5h 归零且未带重置时间时清掉旧重置时间，7d 未上报保持原值
        let clearedFiveHour = kept.merging(BotUsage(fiveHourUsedPercent: 0, fiveHourResetsAt: nil))
        #expect(clearedFiveHour.fiveHourUsedPercent == 0)
        #expect(clearedFiveHour.fiveHourResetsAt == nil)
        #expect(clearedFiveHour.sevenDayUsedPercent == 64)
        #expect(clearedFiveHour.sevenDayResetsAt == fromUnix.sevenDayResetsAt)
    }

    @Test("BotUsage.formatQuota：天+小时、整天、小时+分钟、整小时、不足一小时、已过期与 nil")
    func formatQuotaCountdown() {
        let now = Date(timeIntervalSince1970: 1_796_800_000)

        // 天 + 小时（2 天 3 小时 20 分钟）
        let daysAndHours = now.addingTimeInterval(2 * 86_400 + 3 * 3_600 + 20 * 60)
        #expect(BotUsage.formatQuota(usedPercent: 60, resetsAt: daysAndHours, now: now, isChinese: true) == "60% · 2 天 3 小时后重置")
        #expect(BotUsage.formatQuota(usedPercent: 60, resetsAt: daysAndHours, now: now, isChinese: false) == "60% · resets in 2d 3h")

        // 整天（3 天 0 小时）
        let exactDays = now.addingTimeInterval(3 * 86_400)
        #expect(BotUsage.formatQuota(usedPercent: 45, resetsAt: exactDays, now: now, isChinese: true) == "45% · 3 天后重置")
        #expect(BotUsage.formatQuota(usedPercent: 45, resetsAt: exactDays, now: now, isChinese: false) == "45% · resets in 3d")

        // 小时 + 分钟（2 小时 15 分钟）
        let hoursAndMinutes = now.addingTimeInterval(2 * 3_600 + 15 * 60)
        #expect(BotUsage.formatQuota(usedPercent: 28, resetsAt: hoursAndMinutes, now: now, isChinese: true) == "28% · 2 小时 15 分后重置")
        #expect(BotUsage.formatQuota(usedPercent: 28, resetsAt: hoursAndMinutes, now: now, isChinese: false) == "28% · resets in 2h 15m")

        // 整小时（2 小时 0 分钟，且 1 小时 59 分 10 秒向上取整也应为 2 小时）
        let exactHours = now.addingTimeInterval(2 * 3_600)
        #expect(BotUsage.formatQuota(usedPercent: 80, resetsAt: exactHours, now: now, isChinese: true) == "80% · 2 小时后重置")
        #expect(BotUsage.formatQuota(usedPercent: 80, resetsAt: exactHours, now: now, isChinese: false) == "80% · resets in 2h")
        let roundedUpHour = now.addingTimeInterval(3_600 + 59 * 60 + 10)
        #expect(BotUsage.formatQuota(usedPercent: 80, resetsAt: roundedUpHour, now: now, isChinese: true) == "80% · 2 小时后重置")

        // 不足一小时（45 分钟 & 不足 1 分钟向上取整为 1 分钟）
        let underHour = now.addingTimeInterval(45 * 60)
        #expect(BotUsage.formatQuota(usedPercent: 12, resetsAt: underHour, now: now, isChinese: true) == "12% · 45 分钟后重置")
        #expect(BotUsage.formatQuota(usedPercent: 12, resetsAt: underHour, now: now, isChinese: false) == "12% · resets in 45m")
        let underMinute = now.addingTimeInterval(5)
        #expect(BotUsage.formatQuota(usedPercent: 12, resetsAt: underMinute, now: now, isChinese: true) == "12% · 1 分钟后重置")
        #expect(BotUsage.formatQuota(usedPercent: 12, resetsAt: underMinute, now: now, isChinese: false) == "12% · resets in 1m")

        // 已过期或 nil 仅显示百分比
        #expect(BotUsage.formatQuota(usedPercent: 50, resetsAt: nil, now: now, isChinese: true) == "50%")
        #expect(BotUsage.formatQuota(usedPercent: 50, resetsAt: nil, now: now, isChinese: false) == "50%")
        #expect(BotUsage.formatQuota(usedPercent: 50, resetsAt: now, now: now, isChinese: true) == "50%")
        #expect(BotUsage.formatQuota(usedPercent: 50, resetsAt: now.addingTimeInterval(-60), now: now, isChinese: false) == "50%")
    }

    @Test("ProgressHookInstaller.mergeClaudeStatusLine：首次写入、更新托管路径、保留用户自定义")
    func mergeClaudeStatusLineRules() throws {
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: workspace) }

        let command = try ProgressHookInstaller.writeStatusLineScript(
            in: workspace,
            botId: "bot-1",
            mcpBinary: "/opt/lulubot-mcp",
            homePath: "/tmp/lulu-home"
        )
        let scriptURL = workspace.appendingPathComponent(ProgressHookInstaller.statusLineRelativePath)
        let script = try String(contentsOf: scriptURL, encoding: .utf8)
        #expect(script.contains("statusline --bot-id 'bot-1' --home '/tmp/lulu-home'"))

        // 1. 首次写入
        var fresh: [String: Any] = [:]
        ProgressHookInstaller.mergeClaudeStatusLine(into: &fresh, command: command)
        let first = try #require(fresh["statusLine"] as? [String: Any])
        #expect(first["type"] as? String == "command")
        #expect(first["command"] as? String == command)

        // 2. 已有托管脚本时更新路径
        var managed: [String: Any] = [
            "statusLine": [
                "type": "command",
                "command": "'/old/path/.lulubot/statusline.sh'"
            ]
        ]
        ProgressHookInstaller.mergeClaudeStatusLine(into: &managed, command: command)
        let updated = try #require(managed["statusLine"] as? [String: Any])
        #expect(updated["command"] as? String == command)

        // 3. 用户已配置自定义 statusLine 时原样保留
        var custom: [String: Any] = [
            "statusLine": [
                "type": "command",
                "command": "/usr/local/bin/my-statusline"
            ]
        ]
        ProgressHookInstaller.mergeClaudeStatusLine(into: &custom, command: command)
        let preserved = try #require(custom["statusLine"] as? [String: Any])
        #expect(preserved["command"] as? String == "/usr/local/bin/my-statusline")
    }
}
