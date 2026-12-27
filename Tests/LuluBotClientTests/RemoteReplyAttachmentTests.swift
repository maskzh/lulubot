import Foundation
import LuluBotClient
import LuluBotCore
@testable import LuluBotDesign
import Testing

/// 远程客户端（iOS）：回复里提到的是 server 上的路径，本机并不存在，也不能按本机的 ~ 展开
@MainActor
@Suite("远程回复附件", .serialized)
struct RemoteReplyAttachmentTests {
    /// 后台预编译完成等待上限（并行全量测试时主线程会先排队执行其他 UI 布局测试）
    private static let waitLimit: Duration = .seconds(10)
    /// 轮询间隔
    private static let pollInterval: Duration = .milliseconds(20)

    @Test("~ 按 server 的主目录展开")
    func tildeExpandsWithServerHome() {
        let refs = MediaReferenceExtractor.extract(
            from: "已下好 `~/Downloads/歌.mp3`",
            fileExists: { _ in true },
            homeDirectory: "/Users/server-user"
        )
        #expect(refs.map(\.url.path) == ["/Users/server-user/Downloads/歌.mp3"])
        #expect(refs.first?.kind == .audio)
    }

    @Test("回复附件按模型注入的 fileExists 判断（远程文件本机不存在也要出卡片）")
    func modelUsesInjectedFileExists() async throws {
        let path = "/nonexistent-\(UUID().uuidString)/demo.mp3"
        var task = DispatchTask(id: "r1", botId: "a", botName: "A", prompt: "问题", threadId: "a",  createdAt: Date(timeIntervalSince1970: 1))
        task.status = .completed
        task.reply = TaskReply(text: "文件在 `\(path)`", createdAt: Date(timeIntervalSince1970: 2))
        let model = BotConversationModel(botId: "a", fileExists: { _ in true })
        model.update(tasks: [task])

        let attachments: () -> [MediaReference] = {
            model.displayRows.flatMap { row -> [MediaReference] in
                if case .replyAttachments(_, let items, _, _) = row.kind { items } else { [] }
            }
        }
        let deadline = ContinuousClock.now + Self.waitLimit
        while attachments().isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: Self.pollInterval)
        }
        #expect(attachments().map(\.url.path) == [path])
    }

    @Test("正文里已能点开的普通文件（PDF）照样在底部出文件卡片，Mac 与 iOS 一致")
    func linkedPlainFileStillGetsCard() async throws {
        let pdf = FileManager.default.temporaryDirectory.appendingPathComponent("谱-\(UUID().uuidString).pdf")
        try Data("x".utf8).write(to: pdf)
        defer { try? FileManager.default.removeItem(at: pdf) }
        var task = DispatchTask(id: "r3", botId: "a", botName: "A", prompt: "问题", threadId: "a",  createdAt: Date(timeIntervalSince1970: 1))
        task.status = .completed
        task.reply = TaskReply(text: "已下载到本机：\n\n`\(pdf.path)`", createdAt: Date(timeIntervalSince1970: 2))
        let model = BotConversationModel(botId: "a", fileExists: { FileManager.default.fileExists(atPath: $0) })
        model.update(tasks: [task])

        let attachments: () -> [MediaReference] = {
            model.displayRows.flatMap { row -> [MediaReference] in
                if case .replyAttachments(_, let items, _, _) = row.kind { items } else { [] }
            }
        }
        let deadline = ContinuousClock.now + Self.waitLimit
        while attachments().isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: Self.pollInterval)
        }
        #expect(attachments().map(\.url.path) == [pdf.standardizedFileURL.path])
        #expect(attachments().first?.kind == .file)
    }

    @Test("用户消息里的 ~ 路径按所属 server 主目录展开，且切换 server 主目录后不串缓存")
    func userMessageTildeExpandsWithServerHome() async throws {
        let prompt = "看下 ~/notes/remote-\(UUID().uuidString).md"

        let taskA = DispatchTask(id: "u1", botId: "a", botName: "A", prompt: prompt, threadId: "a",  createdAt: Date(timeIntervalSince1970: 1))
        let modelA = BotConversationModel(botId: "a", fileExists: { _ in true }, homeDirectory: { "/Users/server-a" })
        modelA.update(tasks: [taskA])

        let userLinkPath: (BotConversationModel) -> String? = { model in
            for row in model.displayRows {
                if case .userMessage(_, _, _, _, _, _, _, let attributedTexts) = row.kind,
                   let attributed = attributedTexts[prompt],
                   let url = attributed.runs.compactMap(\.link).first {
                    return url.path
                }
            }
            return nil
        }

        let deadlineA = ContinuousClock.now + Self.waitLimit
        while userLinkPath(modelA) == nil, ContinuousClock.now < deadlineA {
            try await Task.sleep(for: Self.pollInterval)
        }
        #expect(userLinkPath(modelA)?.hasPrefix("/Users/server-a/notes/remote-") == true)

        let taskB = DispatchTask(id: "u2", botId: "b", botName: "B", prompt: prompt, threadId: "b",  createdAt: Date(timeIntervalSince1970: 2))
        let modelB = BotConversationModel(botId: "b", fileExists: { _ in true }, homeDirectory: { "/Users/server-b" })
        modelB.update(tasks: [taskB])

        let deadlineB = ContinuousClock.now + Self.waitLimit
        while userLinkPath(modelB) == nil, ContinuousClock.now < deadlineB {
            try await Task.sleep(for: Self.pollInterval)
        }
        #expect(userLinkPath(modelB)?.hasPrefix("/Users/server-b/notes/remote-") == true)

        // 切回 server-a 时应直接命中 server-a 的缓存（同步立即可得，不串到 server-b）
        let taskC = DispatchTask(id: "u3", botId: "c", botName: "C", prompt: prompt, threadId: "c",  createdAt: Date(timeIntervalSince1970: 3))
        let modelC = BotConversationModel(botId: "c", fileExists: { _ in true }, homeDirectory: { "/Users/server-a" })
        modelC.update(tasks: [taskC])
        #expect(userLinkPath(modelC)?.hasPrefix("/Users/server-a/notes/remote-") == true)
    }

    @Test("回复正文链接点击规范化：支持 ~/、绝对路径、中文路径与行号后缀")
    func transcriptMarkdownLinkNormalization() {
        let remoteHome = "/Users/server-user"
        #expect(
            TranscriptMarkdownView.resolvedLinkURL(for: "~/notes/a.md#L5", homeDirectory: remoteHome)
                == URL(fileURLWithPath: "/Users/server-user/notes/a.md").standardizedFileURL
        )
        #expect(
            TranscriptMarkdownView.resolvedLinkURL(for: "/Users/server-user/app.swift:12:5", homeDirectory: remoteHome)
                == URL(fileURLWithPath: "/Users/server-user/app.swift").standardizedFileURL
        )
        #expect(
            TranscriptMarkdownView.resolvedLinkURL(for: "file:///Users/server-user/文档/说明.md#L10", homeDirectory: remoteHome)
                == URL(fileURLWithPath: "/Users/server-user/文档/说明.md").standardizedFileURL
        )
        #expect(
            TranscriptMarkdownView.resolvedLinkURL(for: URL(string: "file:///Users/server-user/app.swift:12")!, homeDirectory: remoteHome)
                == URL(fileURLWithPath: "/Users/server-user/app.swift").standardizedFileURL
        )
        #expect(
            TranscriptMarkdownView.resolvedLinkURL(for: "https://example.com/a?x=1", homeDirectory: remoteHome)
                == URL(string: "https://example.com/a?x=1")
        )
        #expect(
            TranscriptMarkdownView.resolvedLinkURL(for: "artifact://demo/v2", homeDirectory: remoteHome)
                == URL(string: "artifact://demo/v2")
        )

        // 视图配置携带所属连接的主目录，链接点击按该主目录展开 ~/
        let configuration = TranscriptMarkdownView.Configuration(
            markdown: "说明",
            chatFontSize: .medium,
            homeDirectory: remoteHome
        )
        #expect(
            TranscriptMarkdownView.resolvedLinkURL(for: "~/notes/a.md#L5", configuration: configuration)
                == URL(fileURLWithPath: "/Users/server-user/notes/a.md").standardizedFileURL
        )
        #expect(configuration.homeDirectory == remoteHome)
    }
}
