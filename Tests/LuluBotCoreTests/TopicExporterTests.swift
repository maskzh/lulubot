import Foundation
import Testing
@testable import LuluBotCore

@Suite("话题归档 JSONL")
struct TopicExporterTests {
    /// 测试统一用 UTC，避免本机时区影响文件名断言
    private static let timeZone = TimeZone(identifier: "UTC")!
    /// 两个会话 id 的前 8 位，对应前后两个话题
    private static let firstSession = "aaaa1111-1111-1111-1111-111111111111"
    private static let secondSession = "bbbb2222-2222-2222-2222-222222222222"

    private static func date(_ hour: Int, _ minute: Int, day: Int = 12) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
    }

    private static func makeTask(
        id: String = "t-1",
        prompt: String,
        displayPrompt: String? = nil,
        attachments: MessageAttachments? = nil,
        status: DispatchTaskStatus = .completed,
        isSystemEvent: Bool = false,
        at createdAt: Date
    ) -> DispatchTask {
        DispatchTask(
            id: id,
            botId: "b1",
            botName: "小鹿",
            prompt: prompt,
            displayPrompt: displayPrompt,
            attachments: attachments,
            createdAt: createdAt,
            status: status,
            isSystemEvent: isSystemEvent
        )
    }

    /// 带一次补充、一条过程同步与最终回复的完整任务
    private static func makeFullTask() -> DispatchTask {
        var task = makeTask(
            prompt: "帮我看下构建脚本",
            displayPrompt: "帮我看下构建脚本",
            attachments: MessageAttachments(screenshotPath: "/ws/inbox/t-1/screenshot.png", items: [
                AttachmentItem(kind: .url, displayName: "文档", pathOrURL: "https://example.com/doc")
            ]),
            at: date(9, 15)
        )
        task.followUps = [
            TaskFollowUp(
                id: "fu-1", prompt: "顺便看下签名", displayPrompt: "顺便看下签名",
                attachments: MessageAttachments(items: [AttachmentItem(kind: .file, displayName: "a.pdf", pathOrURL: "/ws/inbox/fu-1/attachments/a.pdf")]),
                createdAt: date(9, 16)
            )
        ]
        task.postReplies = [
            TaskReply(text: "先读一下脚本", createdAt: date(9, 17))
        ]
        task.reply = TaskReply(text: "构建脚本在 scripts 下", createdAt: date(9, 18))
        return task
    }

    /// 按行解码归档内容
    private static func decode(_ jsonl: String) throws -> [TopicArchiveEntry] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try jsonl.split(separator: "\n").map {
            try decoder.decode(TopicArchiveEntry.self, from: Data($0.utf8))
        }
    }

    /// 临时工作目录，用例结束后删除
    private static func makeWorkspace() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("topic-archive-\(UUID().uuidString)")
    }

    @Test("一个任务终态生成一行一条消息，按时间排序且 role / kind / 文本正确")
    func renderTask() throws {
        let jsonl = try #require(TopicExporter.jsonl(for: Self.makeFullTask(), botName: "小鹿"))
        #expect(jsonl.hasSuffix("\n"))
        let entries = try Self.decode(jsonl)
        #expect(entries.count == 4)
        #expect(entries.map(\.ts) == [Self.date(9, 15), Self.date(9, 16), Self.date(9, 17), Self.date(9, 18)])
        #expect(entries.map(\.role) == [.user, .user, .bot, .bot])
        #expect(entries.map(\.kind) == [.prompt, .followup, .post, .reply])
        #expect(entries.map(\.text) == ["帮我看下构建脚本", "顺便看下签名", "先读一下脚本", "构建脚本在 scripts 下"])
        #expect(entries.map(\.taskId) == ["t-1", "t-1", "t-1", "t-1"])
        #expect(entries.allSatisfy { $0.bot == "小鹿" })
        // 附件记为截图与各附件的路径或链接，没有附件时省略
        #expect(entries.map(\.attachments) == [
            ["/ws/inbox/t-1/screenshot.png", "https://example.com/doc"],
            ["/ws/inbox/fu-1/attachments/a.pdf"],
            nil,
            nil
        ])
    }

    @Test("键按字母序编码，没有附件时省略 attachments")
    func keyOrderAndOptionalAttachments() throws {
        let task = Self.makeTask(prompt: "你好", at: Self.date(9, 0))
        let jsonl = try #require(TopicExporter.jsonl(for: task, botName: "小鹿"))
        #expect(jsonl.hasPrefix(#"{"bot":"小鹿","kind":"prompt","role":"user","taskId":"t-1","text":"你好","ts":"#))
    }

    @Test("消息行带上终态时固化的 Agent 绑定与工作目录，取不到时省略字段")
    func agentBindingFieldsAndOmitting() throws {
        var task = Self.makeTask(prompt: "你好", at: Self.date(9, 0))
        task.agentId = "agent-930849"
        task.agentName = "自定义 Claude"
        task.integration = "claudeCode"
        task.agentSessionId = Self.firstSession
        task.cwd = "/tmp/ws"
        let jsonl = try #require(TopicExporter.jsonl(for: task, botName: "小鹿"))
        let entries = try Self.decode(jsonl)
        #expect(entries.allSatisfy {
            $0.agentId == "agent-930849"
                && $0.agentName == "自定义 Claude"
                && $0.integration == "claudeCode"
                && $0.agentSessionId == Self.firstSession
                && $0.cwd == "/tmp/ws"
        })
        // 新增字段同样按字母序排在最前
        #expect(jsonl.hasPrefix(#"{"agentId":"agent-930849","agentName":"自定义 Claude","agentSessionId":"aaaa1111-1111-1111-1111-111111111111","bot":"小鹿","cwd":"/tmp/ws","integration":"claudeCode","#))

        // 旧任务没有绑定信息时整行省略这些字段
        let plain = try #require(TopicExporter.jsonl(for: Self.makeTask(prompt: "你好", at: Self.date(9, 0)), botName: "小鹿"))
        for key in ["agentId", "agentName", "agentSessionId", "cwd", "integration"] {
            #expect(!plain.contains(#""# + key + #"":"#))
        }
    }

    @Test("空话题（没有用户消息）不生成内容")
    func emptyTopic() {
        let proactive = DispatchTask.proactiveMessage(
            for: Bot(id: "b1", name: "小鹿", agentId: "p", workspacePath: "/tmp/b"),
            text: "定时提醒",
            at: Self.date(9, 5)
        )
        #expect(TopicExporter.jsonl(for: proactive, botName: "小鹿") == nil)

        let reset = Self.makeTask(prompt: "", status: .contextReset, at: Self.date(9, 0))
        #expect(TopicExporter.jsonl(for: reset, botName: "小鹿") == nil)
    }

    @Test("系统消息不写入归档")
    func skipsSystemMessages() {
        var system = Self.makeTask(prompt: "卡片回调", isSystemEvent: true, at: Self.date(9, 0))
        system.reply = TaskReply(text: "已处理", createdAt: Self.date(9, 1))
        #expect(TopicExporter.jsonl(for: system, botName: "小鹿") == nil)
    }

    @Test("被取消的任务同样生成消息行")
    func cancelledTaskStillArchived() {
        let task = Self.makeTask(prompt: "做一半被停", status: .cancelled, at: Self.date(9, 0))
        #expect(TopicExporter.jsonl(for: task, botName: "小鹿") != nil)
    }

    @Test("终态任务追加到以话题开始时间与会话 id 命名的文件")
    func writerAppendsToTopicFile() throws {
        let workspace = Self.makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let writer = TopicArchiveWriter(workspacePath: workspace.path, timeZone: Self.timeZone)

        #expect(writer.append(Self.makeFullTask(), botName: "小鹿", sessionId: Self.firstSession, topicStart: Self.date(9, 0)))
        let file = workspace.appendingPathComponent("topics/2026-12-12-0900-aaaa1111.jsonl")
        let entries = try Self.decode(try String(contentsOf: file, encoding: .utf8))
        #expect(entries.count == 4)
        #expect(entries.last?.kind == .reply)
    }

    @Test("写入器把任务上的 Agent 绑定与工作目录带进归档文件")
    func writerIncludesAgentBinding() throws {
        let workspace = Self.makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let writer = TopicArchiveWriter(workspacePath: workspace.path, timeZone: Self.timeZone)

        var task = Self.makeFullTask()
        task.agentId = "agent-930849"
        task.agentName = "自定义 Claude"
        task.integration = "claudeCode"
        task.agentSessionId = Self.firstSession
        task.cwd = workspace.path
        #expect(writer.append(task, botName: "小鹿", sessionId: Self.firstSession, topicStart: Self.date(9, 0)))
        let file = workspace.appendingPathComponent("topics/2026-12-12-0900-aaaa1111.jsonl")
        let entries = try Self.decode(try String(contentsOf: file, encoding: .utf8))
        #expect(entries.allSatisfy {
            $0.agentId == "agent-930849"
                && $0.agentName == "自定义 Claude"
                && $0.integration == "claudeCode"
                && $0.agentSessionId == Self.firstSession
                && $0.cwd == workspace.path
        })
    }

    @Test("同一任务重复进入终态不重复写")    func writerSkipsDuplicates() throws {
        let workspace = Self.makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let writer = TopicArchiveWriter(workspacePath: workspace.path, timeZone: Self.timeZone)
        let task = Self.makeFullTask()

        #expect(writer.append(task, botName: "小鹿", sessionId: Self.firstSession, topicStart: Self.date(9, 0)))
        #expect(writer.append(task, botName: "小鹿", sessionId: Self.firstSession, topicStart: Self.date(9, 0)) == false)
        let file = workspace.appendingPathComponent("topics/2026-12-12-0900-aaaa1111.jsonl")
        #expect(try Self.decode(try String(contentsOf: file, encoding: .utf8)).count == 4)
    }

    @Test("重启后新写入器在 topicStart 缺失时复用已有话题文件")
    func writerReusesExistingTopicFileAfterRestart() throws {
        let workspace = Self.makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let first = TopicArchiveWriter(workspacePath: workspace.path, timeZone: Self.timeZone)
        #expect(first.append(Self.makeTask(id: "a", prompt: "第一个话题", at: Self.date(9, 10)), botName: "小鹿", sessionId: Self.firstSession, topicStart: Self.date(9, 0)))

        // 模拟重启：新实例、上下文重置标记已被挤出、topicStart 为 nil
        let restarted = TopicArchiveWriter(workspacePath: workspace.path, timeZone: Self.timeZone)
        #expect(restarted.append(Self.makeTask(id: "b", prompt: "重启后继续", at: Self.date(9, 20)), botName: "小鹿", sessionId: Self.firstSession, topicStart: nil))

        let directory = workspace.appendingPathComponent("topics")
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(names == ["2026-12-12-0900-aaaa1111.jsonl"])
        let entries = try Self.decode(try String(contentsOf: directory.appendingPathComponent(names[0]), encoding: .utf8))
        #expect(entries.map(\.taskId) == ["a", "b"])
    }

    @Test("跨上下文重置后按新会话写到不同文件")
    func writerSplitsTopicsBySession() throws {
        let workspace = Self.makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let writer = TopicArchiveWriter(workspacePath: workspace.path, timeZone: Self.timeZone)
        let first = Self.makeTask(id: "a", prompt: "第一个话题", at: Self.date(9, 10))
        let second = Self.makeTask(id: "b", prompt: "第二个话题", at: Self.date(10, 10))

        #expect(writer.append(first, botName: "小鹿", sessionId: Self.firstSession, topicStart: Self.date(9, 0)))
        #expect(writer.append(second, botName: "小鹿", sessionId: Self.secondSession, topicStart: Self.date(10, 0)))

        let directory = workspace.appendingPathComponent("topics")
        let names = Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
        #expect(names == ["2026-12-12-0900-aaaa1111.jsonl", "2026-12-12-1000-bbbb2222.jsonl"])
        for name in names {
            let entries = try Self.decode(try String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8))
            #expect(entries.count == 1)
        }
    }

    @Test("归档文件名按话题开始时间生成")
    func fileName() {
        #expect(TopicExporter.fileName(for: Self.date(9, 15), timeZone: Self.timeZone) == "2026-12-12-0915")
    }
}
