import Foundation
import Testing
@testable import LuluBotCore

@Suite("过程活动与过程步骤统一文案", .serialized)
struct ActivityProgressTests {
    private func decode<T: Decodable>(_ type: T.Type, from json: String) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(type, from: Data(json.utf8))
    }

    @Test("老数据只有 text 时回退展示 text")
    func legacyTextFallback() throws {
        let old = try decode(TaskStep.self, from: #"{"text":"读取 main.go","createdAt":"2026-12-29T00:00:00Z"}"#)
        #expect(old.text == "读取 main.go")
        #expect(old.kind == nil)
        #expect(old.localizedMessage == "读取 main.go")
        #expect(old.endedAt == nil)
        #expect(old.durationLabel == nil)
    }

    @Test("未知 kind 宽松解码为 callingTool，不导致整条任务解码失败")
    func unknownKindLenientDecode() throws {
        let taskJSON = #"{"id":"t1","botId":"a","botName":"A","prompt":"p","threadId":"a","createdAt":"2026-12-29T00:00:00Z","status":"completed","followUps":[],"postReplies":[],"steps":[{"id":"c1","kind":"futureTool","detail":"foo","createdAt":"2026-12-29T00:00:01Z"},{"text":"旧文案","kind":"futureTool","createdAt":"2026-12-29T00:00:02Z"}],"replyReminded":false,"isSystemEvent":false}"#
        let task = try decode(DispatchTask.self, from: taskJSON)
        #expect(task.steps.count == 2)
        #expect(task.steps[0].kind == .callingTool)
        #expect(task.steps[0].localizedMessage == L("调用 foo", "Calling foo"))
        #expect(task.steps[1].kind == .callingTool)
        #expect(task.steps[1].localizedMessage == "旧文案")

        let activity = try decode(BotActivity.self, from: #"{"botId":"a","kind":"futureTool","detail":"bar","updatedAt":"2026-12-29T00:00:00Z"}"#)
        #expect(activity.kind == .callingTool)
        #expect(activity.localizedMessage == L("调用 bar", "Calling bar"))
    }

    @Test("单工具 / 并行工具 / 步骤双语文案")
    func bilingualCopy() {
        let original = L10n.preferredLanguage
        defer { L10n.preferredLanguage = original }

        L10n.preferredLanguage = .zhHans
        #expect(ActivityText.localized(kind: .readingFile, detail: "main.swift") == "读取 main.swift")
        #expect(ActivityText.localized(kind: .searchingFiles, detail: "hello") == "检索 hello")
        #expect(ActivityText.localized(kind: .searchingFiles) == "检索文件")
        #expect(ActivityText.localized(kind: .searchingWeb, detail: "go.dev") == "搜索 go.dev")
        #expect(ActivityText.localized(kind: .searchingWeb) == "搜索网页")
        #expect(ActivityText.localized(kind: .delegatingSubtask, detail: "read note") == "委派 read note")
        #expect(ActivityText.localized(kind: .delegatingSubtask) == "委派子任务")
        #expect(ActivityText.localized(kind: .runningCommand, detail: "go test", activeCount: 3) == "运行 go test 等 3 项")
        #expect(ActivityText.localized(kind: .runningCommand, detail: "go test", activeCount: 1) == "运行 go test")

        L10n.preferredLanguage = .english
        #expect(ActivityText.localized(kind: .readingFile, detail: "main.swift") == "Reading main.swift")
        #expect(ActivityText.localized(kind: .searchingFiles, detail: "hello") == "Searching hello")
        #expect(ActivityText.localized(kind: .searchingFiles) == "Searching files")
        #expect(ActivityText.localized(kind: .searchingWeb, detail: "go.dev") == "Searching go.dev")
        #expect(ActivityText.localized(kind: .searchingWeb) == "Searching the web")
        #expect(ActivityText.localized(kind: .delegatingSubtask, detail: "read note") == "Delegating read note")
        #expect(ActivityText.localized(kind: .delegatingSubtask) == "Delegating")
        #expect(ActivityText.localized(kind: .runningCommand, detail: "go test", activeCount: 3) == "Running go test +2")

        let parallel = BotActivity(botId: "a", kind: .readingFile, detail: "a.go", activeCount: 2, updatedAt: Date())
        #expect(parallel.localizedMessage == "Reading a.go +1")
    }

    @Test("步数不拼进 BotRuntimeStatus 文案，只由会话内思考行单独展示")
    func stepNotInRuntimeStatusMessage() {
        let original = L10n.preferredLanguage
        defer { L10n.preferredLanguage = original }
        let now = Date()
        let activity = BotActivity(botId: "a", kind: .runningCommand, detail: "go test", step: 5, updatedAt: now)

        L10n.preferredLanguage = .zhHans
        let chineseStatus = BotRuntimeStatus(state: .working).resolving(
            hasPendingTasks: true,
            agentIntegration: .claudeCode,
            agentName: "Claude Code",
            activity: activity,
            now: now
        )
        #expect(chineseStatus.message == "运行 go test")
        #expect(chineseStatus.thinkingLabel(agentName: "Claude Code") == "运行 go test")
        #expect(!chineseStatus.thinkingLabel(agentName: "Claude Code").contains("第 5 步"))

        L10n.preferredLanguage = .english
        let englishStatus = BotRuntimeStatus(state: .working).resolving(
            hasPendingTasks: true,
            agentIntegration: .claudeCode,
            agentName: "Claude Code",
            activity: activity,
            now: now
        )
        #expect(englishStatus.message == "Running go test")
        #expect(englishStatus.thinkingLabel(agentName: "Claude Code") == "Running go test")
        #expect(!englishStatus.thinkingLabel(agentName: "Claude Code").contains("Step 5"))
    }

    @Test("单步耗时格式化边界：<1s 不显示，>=1s 显示秒，分钟显示 m/s")
    func durationFormatting() {
        let start = Date(timeIntervalSince1970: 100)
        #expect(TaskStep(createdAt: start, endedAt: start.addingTimeInterval(0.9)).durationLabel == nil)
        #expect(TaskStep(createdAt: start, endedAt: nil).durationLabel == nil)
        #expect(TaskStep(createdAt: start, endedAt: start.addingTimeInterval(1.0)).durationLabel == "1s")
        #expect(TaskStep(createdAt: start, endedAt: start.addingTimeInterval(12.4)).durationLabel == "12s")
        #expect(TaskStep(createdAt: start, endedAt: start.addingTimeInterval(60)).durationLabel == "1m")
        #expect(TaskStep(createdAt: start, endedAt: start.addingTimeInterval(65)).durationLabel == "1m 5s")
    }
}
