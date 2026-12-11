import Foundation
import LuluBotClient
import LuluBotCore
@testable import LuluBotDesign
import Testing

/// 远程客户端（iOS）：回复里提到的是 server 上的路径，本机并不存在，也不能按本机的 ~ 展开
@MainActor
@Suite("远程回复附件")
struct RemoteReplyAttachmentTests {
    /// 后台预编译完成等待上限
    private static let waitLimit: Duration = .seconds(2)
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
        var task = DispatchTask(id: "r1", botId: "a", botName: "A", prompt: "问题", groupId: nil, inboxDirPath: "/tmp/r1", createdAt: Date(timeIntervalSince1970: 1))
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
        var task = DispatchTask(id: "r3", botId: "a", botName: "A", prompt: "问题", groupId: nil, inboxDirPath: "/tmp/r3", createdAt: Date(timeIntervalSince1970: 1))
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
}
