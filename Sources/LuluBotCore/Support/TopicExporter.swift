import Foundation

/// 话题归档中的一条消息（JSONL 一行）
public struct TopicArchiveEntry: Codable, Equatable, Sendable {
    /// 消息角色
    public enum Role: String, Codable, Sendable {
        /// 用户侧输入（含其他 Bot 与 IM 发来的请求）
        case user
        /// 本 Bot 输出
        case bot
    }

    /// 消息类型
    public enum Kind: String, Codable, Sendable {
        /// 任务主消息
        case prompt
        /// 任务进行中的补充（插话）
        case followup
        /// 带 task_id 的过程同步
        case post
        /// 最终回复
        case reply
    }

    public let ts: Date
    public let role: Role
    public let kind: Kind
    public let text: String
    public let taskId: String
    public let bot: String
    /// Bot 绑定的外部 Agent id（取不到时省略）
    public let agentId: String?
    /// Agent 显示名
    public let agentName: String?
    /// Agent 接入方式（如 claudeCode / pi）
    public let integration: String?
    /// Agent 原始会话 id，可直接定位其会话记录文件
    public let agentSessionId: String?
    /// Bot 工作目录（Claude Code 按 cwd 存放会话目录）
    public let cwd: String?
    /// 该条消息带的截图与附件路径或链接（没有时省略）
    public let attachments: [String]?

    public init(
        ts: Date,
        role: Role,
        kind: Kind,
        text: String,
        taskId: String,
        bot: String,
        agentId: String? = nil,
        agentName: String? = nil,
        integration: String? = nil,
        agentSessionId: String? = nil,
        cwd: String? = nil,
        attachments: [String]? = nil
    ) {
        self.ts = ts
        self.role = role
        self.kind = kind
        self.text = text
        self.taskId = taskId
        self.bot = bot
        self.agentId = agentId
        self.agentName = agentName
        self.integration = integration
        self.agentSessionId = agentSessionId
        self.cwd = cwd
        self.attachments = attachments
    }
}

/// 把任务内的消息渲染成话题归档 JSONL：每行一条，按时间排序，键固定字母序
public enum TopicExporter {
    /// 归档文件名的时间格式（取话题开始时间）
    public static let fileNameDateFormat = "yyyy-MM-dd-HHmm"

    /// 归档文件名（不含扩展名）
    public static func fileName(for date: Date, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = fileNameDateFormat
        formatter.timeZone = timeZone
        return formatter.string(from: date)
    }

    /// 单个任务的消息行（按时间排序）；上下文重置标记、系统消息与群成员任务不归档
    /// Agent 绑定信息从任务的终态快照上读取
    public static func entries(for task: DispatchTask, botName: String) -> [TopicArchiveEntry] {
        guard task.status != .contextReset, !task.isSystemMessage, !task.isGroupMemberTask else { return [] }
        var pending: [(index: Int, entry: TopicArchiveEntry)] = []
        var nextIndex = 0
        // 主动推送没有用户输入，只归档 Bot 的正文
        if !task.isProactive {
            let prompt = task.userFacingPrompt
            if !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                pending.append((nextIndex, entry(task, botName: botName, role: .user, kind: .prompt, text: prompt, at: task.createdAt, attachments: task.attachments)))
                nextIndex += 1
            }
            for followUp in task.followUps {
                let text = followUp.userFacingPrompt
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                pending.append((nextIndex, entry(task, botName: botName, role: .user, kind: .followup, text: text, at: followUp.createdAt, attachments: followUp.attachments)))
                nextIndex += 1
            }
        }
        for post in task.postReplies {
            pending.append((nextIndex, entry(task, botName: botName, role: .bot, kind: .post, text: post.text, at: post.createdAt, attachments: nil)))
            nextIndex += 1
        }
        if let reply = task.reply {
            pending.append((nextIndex, entry(task, botName: botName, role: .bot, kind: .reply, text: reply.text, at: reply.createdAt, attachments: nil)))
            nextIndex += 1
        }
        // 同一时间保持原有先后
        return pending.sorted {
            $0.entry.ts == $1.entry.ts ? $0.index < $1.index : $0.entry.ts < $1.entry.ts
        }.map(\.entry)
    }

    /// 单个任务的 JSONL；任务里没有用户消息时返回 nil（不写文件）
    public static func jsonl(for task: DispatchTask, botName: String) -> String? {
        let entries = entries(for: task, botName: botName)
        guard entries.contains(where: { $0.role == .user }) else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let lines = entries.compactMap { entry in
            (try? encoder.encode(entry)).flatMap { String(data: $0, encoding: .utf8) }
        }
        guard lines.count == entries.count else { return nil }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func entry(
        _ task: DispatchTask,
        botName: String,
        role: TopicArchiveEntry.Role,
        kind: TopicArchiveEntry.Kind,
        text: String,
        at date: Date,
        attachments: MessageAttachments?
    ) -> TopicArchiveEntry {
        TopicArchiveEntry(
            ts: date,
            role: role,
            kind: kind,
            text: text,
            taskId: task.id,
            bot: botName,
            agentId: task.agentId,
            agentName: task.agentName,
            integration: task.integration,
            agentSessionId: task.agentSessionId,
            cwd: task.cwd,
            attachments: attachments.map { [$0.screenshotPath].compactMap { $0 } + $0.items.map(\.pathOrURL) }.flatMap { $0.isEmpty ? nil : $0 }
        )
    }
}
