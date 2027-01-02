import Foundation
@testable import LuluBotClient
import LuluBotCore
import Testing

/// 测试用同步闸门：先 release 后 wait 立即返回，绝不丢信号或挂起
@MainActor
private final class TestDownloadGate {
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var started = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []

    /// 标记下载已进入 fetcher
    func markStarted() {
        started = true
        for waiter in startWaiters { waiter.resume() }
        startWaiters.removeAll()
    }

    /// 等待 fetcher 被调用
    func waitStarted() async {
        if started { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    /// 等待放行；已放行时立即返回
    func wait() async {
        if released { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    /// 放行所有等待中的下载
    func release() {
        released = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}

@MainActor
@Suite("远程文件上传复用缓存与统一加载交互")
struct RemoteFilesCacheAndLoadingTests {
    /// 测试用宽限时长（短于真实 150ms，让慢速与快速分支都能稳定快速验证）
    private static let testRevealDelay: Duration = .milliseconds(30)
    /// 等待异步状态变化的超时上限（并行全量测试时主线程会被窗口类 UI 测试连续占用数秒，只在真正失败时才会等满）
    private static let waitTimeout: Duration = .seconds(30)
    /// 轮询等待的间隔
    private static let pollInterval: Duration = .milliseconds(10)

    /// 在主线程上轮询等待条件成立，超时返回 false
    private func waitUntil(_ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + Self.waitTimeout
        while !condition() {
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: Self.pollInterval)
        }
        return true
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lulubot-remote-files-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("上传后暂存并在 server 推送 inbox 路径后直接写入缓存，再次打开零下载")
    func stagedUploadsClaimedIntoCacheForTaskAndFollowUp() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        var fetchCount = 0
        let files = RemoteFiles(
            cacheRootOverride: root.appendingPathComponent("cache", isDirectory: true),
            forceRemote: true,
            revealDelay: Self.testRevealDelay
        ) { _, _ in
            fetchCount += 1
            return nil
        }

        // 准备 3 个临时源文件（普通附件、截图、补充消息附件），暂存后立即删除原文件模拟系统清理临时目录
        let sourceDoc = root.appendingPathComponent("report.pdf")
        let sourceShot = root.appendingPathComponent("shot.png")
        let sourceFollowUp = root.appendingPathComponent("extra.txt")
        let docData = Data("pdf-bytes".utf8)
        let shotData = Data("png-bytes".utf8)
        let followUpData = Data("extra-bytes".utf8)
        try docData.write(to: sourceDoc)
        try shotData.write(to: sourceShot)
        try followUpData.write(to: sourceFollowUp)

        let docId = "att-doc-1"
        let followUpAttId = "att-fu-1"
        files.stagePendingUploads([
            (key: docId, localURL: sourceDoc),
            (key: RemoteFiles.screenshotAttachmentKey, localURL: sourceShot),
            (key: followUpAttId, localURL: sourceFollowUp)
        ], conversationId: "bot-1")

        try FileManager.default.removeItem(at: sourceDoc)
        try FileManager.default.removeItem(at: sourceShot)
        try FileManager.default.removeItem(at: sourceFollowUp)

        let remoteDocPath = "/Users/server/.lulubot/bots/bot-1/inbox/t1/attachments/report.pdf"
        let remoteShotPath = "/Users/server/.lulubot/bots/bot-1/inbox/t1/screenshot.png"
        let remoteFollowUpPath = "/Users/server/.lulubot/bots/bot-1/inbox/fu1/attachments/extra.txt"

        var task = DispatchTask(
            id: "t1",
            botId: "bot-1",
            botName: "Bot",
            prompt: "看附件", threadId: "bot-1",
            createdAt: Date(timeIntervalSince1970: 1)
        )
        task.attachments = MessageAttachments(
            screenshotPath: remoteShotPath,
            items: [AttachmentItem(id: docId, kind: .file, displayName: "report.pdf", pathOrURL: remoteDocPath)]
        )
        task.followUps = [
            TaskFollowUp(
                id: "fu1",
                prompt: "补充文件",
                attachments: MessageAttachments(
                    items: [AttachmentItem(id: followUpAttId, kind: .file, displayName: "extra.txt", pathOrURL: remoteFollowUpPath)]
                ),
                createdAt: Date(timeIntervalSince1970: 2)
            )
        ]

        files.claimPendingUploads(in: [task])

        // 三个文件都已直接进入本机缓存，无需再向 server 拉取
        let docResult = await files.fetchForPresentation(URL(fileURLWithPath: remoteDocPath))
        let shotResult = await files.fetchForPresentation(URL(fileURLWithPath: remoteShotPath))
        let followUpResult = await files.fetchForPresentation(URL(fileURLWithPath: remoteFollowUpPath))

        guard case .ready(let localDoc) = docResult,
              case .ready(let localShot) = shotResult,
              case .ready(let localFollowUp) = followUpResult else {
            Issue.record("已认领的上传文件应直接命中本机缓存")
            return
        }
        #expect(try Data(contentsOf: localDoc) == docData)
        #expect(try Data(contentsOf: localShot) == shotData)
        #expect(try Data(contentsOf: localFollowUp) == followUpData)
        #expect(files.isDownloaded(remoteDocPath))
        #expect(files.isDownloaded(remoteShotPath))
        #expect(files.isDownloaded(remoteFollowUpPath))
        #expect(fetchCount == 0)
        #expect(files.activeDownload == nil)
    }

    @Test("发送失败时丢弃待认领暂存，不残留缓存")
    func discardPendingUploadsPreventsClaim() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let files = RemoteFiles(
            cacheRootOverride: root.appendingPathComponent("cache", isDirectory: true),
            forceRemote: true
        )
        let source = root.appendingPathComponent("draft.txt")
        try Data("draft".utf8).write(to: source)

        files.stagePendingUploads([(key: "k1", localURL: source)], conversationId: "bot-1")
        files.discardPendingUploads(for: "bot-1")

        let remotePath = "/Users/server/.lulubot/bots/bot-1/inbox/t1/attachments/draft.txt"
        var task = DispatchTask(id: "t1", botId: "bot-1", botName: "Bot", prompt: "x", threadId: "bot-1",  createdAt: Date())
        task.attachments = MessageAttachments(items: [AttachmentItem(id: "k1", kind: .file, displayName: "draft.txt", pathOrURL: remotePath)])
        files.claimPendingUploads(in: [task])

        #expect(files.cached(remotePath) == nil)
    }

    @Test("远程下载超过宽限时长后展示统一加载进度，完成后清除并返回本地文件")
    func slowDownloadShowsActiveProgressAndClearsOnFinish() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let payload = Data("remote-file-body".utf8)
        let gate = TestDownloadGate()
        var reportProgress: (@MainActor (Double) -> Void)?
        let files = RemoteFiles(
            cacheRootOverride: root.appendingPathComponent("cache", isDirectory: true),
            forceRemote: true,
            revealDelay: Self.testRevealDelay
        ) { _, onProgress in
            reportProgress = onProgress
            gate.markStarted()
            await gate.wait()
            onProgress(1.0)
            return payload
        }
        // 无论如何都放行下载，防止断言提前返回时把测试任务永久挂起
        defer { gate.release() }

        let remoteURL = URL(fileURLWithPath: "/Users/server/docs/manual.pdf")
        let fetchTask = Task { @MainActor in
            await files.fetchForPresentation(remoteURL, displayName: "manual.pdf")
        }

        // 先等真正进入 fetcher，避免主线程排队把前置等待算进宽限期断言
        await gate.waitStarted()
        reportProgress?(0.5)
        let activeShown = await waitUntil { files.activeDownload != nil }
        #expect(activeShown, "宽限期后应展示顶部加载胶囊并开始下载")

        #expect(files.activeDownload?.displayName == "manual.pdf")
        #expect(files.activeDownload?.path == remoteURL.path)
        #expect((files.activeDownload?.progress ?? 0) >= 0.5)

        gate.release()
        let result = await fetchTask.value
        guard case .ready(let localURL) = result else {
            Issue.record("下载完成后应返回 .ready")
            return
        }
        #expect(try Data(contentsOf: localURL) == payload)
        #expect(files.activeDownload == nil)
    }

    @Test("极快完成的远程下载不闪烁顶部加载胶囊")
    func fastDownloadDoesNotFlashActiveDownload() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let files = RemoteFiles(
            cacheRootOverride: root.appendingPathComponent("cache", isDirectory: true),
            forceRemote: true,
            revealDelay: .milliseconds(200)
        ) { _, onProgress in
            onProgress(1.0)
            return Data("tiny".utf8)
        }

        let result = await files.fetchForPresentation(URL(fileURLWithPath: "/Users/server/tiny.txt"))
        guard case .ready = result else {
            Issue.record("应返回 .ready")
            return
        }
        #expect(files.activeDownload == nil)
    }

    @Test("主动取消下载返回 .cancelled 并立即收起加载胶囊；下载失败返回 .failed")
    func cancelAndFailureDistinguished() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let slowFiles = RemoteFiles(
            cacheRootOverride: root.appendingPathComponent("cache-cancel", isDirectory: true),
            forceRemote: true,
            revealDelay: Self.testRevealDelay
        ) { _, _ in
            try? await Task.sleep(for: .seconds(5))
            return Data("late".utf8)
        }

        let remoteURL = URL(fileURLWithPath: "/Users/server/big.zip")
        let fetchTask = Task { @MainActor in
            await slowFiles.fetchForPresentation(remoteURL)
        }
        let activeShown = await waitUntil { slowFiles.activeDownload != nil }
        #expect(activeShown, "慢速下载超过宽限期后应展示加载胶囊")
        #expect(slowFiles.activeDownload?.displayName == "big.zip")

        slowFiles.cancelActiveDownload()
        #expect(slowFiles.activeDownload == nil)
        let cancelResult = await fetchTask.value
        #expect(cancelResult == .cancelled)

        let failingFiles = RemoteFiles(
            cacheRootOverride: root.appendingPathComponent("cache-fail", isDirectory: true),
            forceRemote: true,
            revealDelay: Self.testRevealDelay
        ) { _, _ in
            nil
        }
        let failResult = await failingFiles.fetchForPresentation(URL(fileURLWithPath: "/Users/server/missing.pdf"))
        #expect(failResult == .failed)
        #expect(failingFiles.activeDownload == nil)
    }

    @Test("下载闸门先释放后等待不丢信号，下载流程不会因释放时机而挂起")
    func downloadGateReleaseBeforeWaitStillCompletes() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let payload = Data("gate-body".utf8)
        let gate = TestDownloadGate()
        let files = RemoteFiles(
            cacheRootOverride: root.appendingPathComponent("cache", isDirectory: true),
            forceRemote: true,
            revealDelay: Self.testRevealDelay
        ) { _, onProgress in
            onProgress(0.5)
            await gate.wait()
            onProgress(1.0)
            return payload
        }
        // 模拟 release 先于 fetcher 进入 wait：之后等待必须立即返回而不是永久挂起
        gate.release()
        let result = await files.fetchForPresentation(URL(fileURLWithPath: "/Users/server/gate.pdf"))
        guard case .ready(let localURL) = result else {
            Issue.record("先释放的闸门不应让下载挂起")
            return
        }
        #expect(try Data(contentsOf: localURL) == payload)
    }
}
