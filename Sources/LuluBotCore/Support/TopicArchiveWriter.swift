import Foundation

/// 话题归档写入器：任务进入终态时把消息行追加到当前话题的 JSONL 文件（同一实例只在单个线程内使用）
public final class TopicArchiveWriter {
    /// 话题文件名中会话 id 截取的长度，用于区分不同话题
    public static let sessionIdPrefixLength = 8
    /// 话题归档文件扩展名
    private static let fileExtension = ".jsonl"

    /// 归档目录（<Bot 工作目录>/topics）
    private let directory: URL
    /// 归档文件名使用的时区
    private let timeZone: TimeZone
    /// 已写入的任务 id：同一任务终态可能重复触发，按 taskId 去重
    private var archivedTaskIds: Set<String> = []
    /// 会话 id → 该会话的话题文件（首次写入时确定并记住）
    private var files: [String: URL] = [:]

    public init(workspacePath: String, timeZone: TimeZone = .current) {
        directory = URL(fileURLWithPath: workspacePath, isDirectory: true)
            .appendingPathComponent("topics", isDirectory: true)
        self.timeZone = timeZone
    }

    /// 追加任务到所属会话的话题文件；没有用户消息、已写过或写入失败时返回 false
    /// - Parameter topicStart: 会话对应上下文重置标记的时间；没有标记时用首次写入时间
    @discardableResult
    public func append(_ task: DispatchTask, botName: String, sessionId: String, topicStart: Date?) -> Bool {
        guard !archivedTaskIds.contains(task.id),
              let content = TopicExporter.jsonl(for: task, botName: botName) else { return false }
        let file = files[sessionId] ?? topicFile(sessionId: sessionId, topicStart: topicStart)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: file.path) {
                FileManager.default.createFile(atPath: file.path, contents: nil)
            }
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(content.utf8))
        } catch {
            // 归档失败只记录日志，不影响任务主流程
            print("话题归档写入失败（\(file.path)）：\(error.localizedDescription)")
            return false
        }
        files[sessionId] = file
        archivedTaskIds.insert(task.id)
        return true
    }

    private func topicFile(sessionId: String, topicStart: Date?) -> URL {
        let suffix = String(sessionId.prefix(Self.sessionIdPrefixLength))
        // 重启后话题标记可能已被 200 条上限挤出，磁盘上已有该会话的文件时直接复用
        if let existing = existingTopicFile(suffix: suffix) { return existing }
        let start = topicStart ?? Date()
        return directory.appendingPathComponent("\(TopicExporter.fileName(for: start, timeZone: timeZone))-\(suffix)\(Self.fileExtension)")
    }

    private func existingTopicFile(suffix: String) -> URL? {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        guard let name = names.filter({ $0.hasSuffix("-\(suffix)\(Self.fileExtension)") }).max() else { return nil }
        return directory.appendingPathComponent(name)
    }
}
