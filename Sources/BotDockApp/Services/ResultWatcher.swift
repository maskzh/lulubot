import BotDockCore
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
    private var onResultReady: ((DispatchTask, String) -> Void)?
    private var onTimeout: ((DispatchTask) -> Void)?

    func start(
        onResultReady: @escaping (DispatchTask, String) -> Void,
        onTimeout: @escaping (DispatchTask) -> Void
    ) {
        self.onResultReady = onResultReady
        self.onTimeout = onTimeout
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: Self.pollIntervalSeconds, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.checkResults()
            }
        }
    }

    func watch(_ task: DispatchTask) {
        watchedTasks[task.id] = task
    }

    func stopWatching(taskId: String) {
        watchedTasks.removeValue(forKey: taskId)
    }

    private func checkResults() {
        let fm = FileManager.default
        let now = Date()
        for (taskId, task) in watchedTasks {
            if fm.fileExists(atPath: task.resultFilePath),
               let content = try? String(contentsOfFile: task.resultFilePath, encoding: .utf8) {
                let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    watchedTasks.removeValue(forKey: taskId)
                    onResultReady?(task, trimmed)
                    continue
                }
            }
            if now.timeIntervalSince(task.createdAt) > Self.resultTimeoutSeconds {
                watchedTasks.removeValue(forKey: taskId)
                onTimeout?(task)
            }
        }
    }
}
