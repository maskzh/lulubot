import BotDockCore
import Foundation

/// 监听进行中任务的 result.md 文件落盘，触发结果回显
@MainActor
final class ResultWatcher {
    /// 轮询间隔（秒）
    private static let pollIntervalSeconds: TimeInterval = 1.0

    private var timer: Timer?
    private var watchedTasks: [String: DispatchTask] = [:]
    private var onResultReady: ((DispatchTask, String) -> Void)?

    func start(onResultReady: @escaping (DispatchTask, String) -> Void) {
        self.onResultReady = onResultReady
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
        for (taskId, task) in watchedTasks {
            guard fm.fileExists(atPath: task.resultFilePath),
                  let content = try? String(contentsOfFile: task.resultFilePath, encoding: .utf8) else {
                continue
            }
            let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            watchedTasks.removeValue(forKey: taskId)
            onResultReady?(task, trimmed)
        }
    }
}
