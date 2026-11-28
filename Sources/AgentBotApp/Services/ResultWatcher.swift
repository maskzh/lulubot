import AgentBotCore
import Foundation

/// 监听进行中任务的 result.md 文件落盘，触发结果回显
@MainActor
final class ResultWatcher {
    /// 轮询间隔（秒）
    private static let pollIntervalSeconds: TimeInterval = 1.0
    /// 任务从创建起最长等待结果的时间（秒），超时视为失败
    nonisolated static let resultTimeoutSeconds: TimeInterval = 30 * 60

    private var timer: Timer?
    private var watchedTasks: [String: DispatchTask] = [:]
    /// 每个任务开始计时的时间（重试时从重试时刻重新计时）
    private var watchStartedAt: [String: Date] = [:]
    private var onResultReady: ((DispatchTask, String) -> Void)?
    private var onTimeout: ((DispatchTask) -> Void)?
    private var isStillActive: ((DispatchTask) -> Bool)?

    func start(
        onResultReady: @escaping (DispatchTask, String) -> Void,
        onTimeout: @escaping (DispatchTask) -> Void,
        isStillActive: ((DispatchTask) -> Bool)? = nil
    ) {
        self.onResultReady = onResultReady
        self.onTimeout = onTimeout
        self.isStillActive = isStillActive
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: Self.pollIntervalSeconds, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.checkResults()
            }
        }
    }

    func watch(_ task: DispatchTask, since start: Date? = nil) {
        watchedTasks[task.id] = task
        watchStartedAt[task.id] = start ?? task.createdAt
    }

    /// 启动恢复时立刻检查一次磁盘上已落盘的结果（无需等待首个轮询周期）
    func checkNow() {
        checkResults()
    }

    func stopWatching(taskId: String) {
        watchedTasks.removeValue(forKey: taskId)
        watchStartedAt.removeValue(forKey: taskId)
    }

    private func checkResults() {
        let fm = FileManager.default
        let now = Date()
        for (taskId, task) in watchedTasks {
            if fm.fileExists(atPath: task.resultFilePath),
               let content = try? String(contentsOfFile: task.resultFilePath, encoding: .utf8) {
                let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    stopWatching(taskId: taskId)
                    onResultReady?(task, trimmed)
                    continue
                }
            }
            if now.timeIntervalSince(watchStartedAt[taskId] ?? task.createdAt) > Self.resultTimeoutSeconds {
                // Bot 或其编码子 Agent 仍在活跃工作时继续等待，避免误判长编码任务超时
                if isStillActive?(task) == true { continue }
                stopWatching(taskId: taskId)
                onTimeout?(task)
            }
        }
    }
}
