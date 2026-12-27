import Foundation

/// 项目主页导航引用（跨服务器：serverId + projectId）
public struct ProjectHomeRef: Hashable, Sendable {
    public let serverId: String
    public let projectId: String
    public var compositeKey: String { "\(serverId)|\(projectId)" }

    public init(serverId: String, projectId: String) {
        self.serverId = serverId
        self.projectId = projectId
    }
}

/// 项目状态（对应服务端 `active | archiving | archived`）
public enum ProjectStatus: String, Codable, Equatable, Sendable {
    /// 活跃，可派单与写看板
    case active
    /// 归档中，禁止新派单与延迟唤醒
    case archiving
    /// 已归档，看板冻结、项目角色停服
    case archived
}

/// 项目（客户端只解码界面实际用到的字段）
public struct Project: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public var name: String
    /// 外部项目目录引用，为空时项目文档位于服务端托管目录
    public var dir: String?
    /// 项目 Lead 的 Bot ID
    public var leadBotId: String
    /// 仅存受邀的长期角色；项目角色按 `Bot.projectId` 反查
    public var memberBotIds: [String]
    public var status: ProjectStatus
    public var createdAt: Date
    public var archivedAt: Date?

    public init(
        id: String,
        name: String,
        dir: String? = nil,
        leadBotId: String,
        memberBotIds: [String] = [],
        status: ProjectStatus = .active,
        createdAt: Date = Date(),
        archivedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.dir = dir
        self.leadBotId = leadBotId
        self.memberBotIds = memberBotIds
        self.status = status
        self.createdAt = createdAt
        self.archivedAt = archivedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case dir
        case leadBotId
        case memberBotIds
        case status
        case createdAt
        case archivedAt
    }

    /// 容错解码：缺省 `memberBotIds` 取空数组，缺省 `status` 视为活跃
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        dir = try c.decodeIfPresent(String.self, forKey: .dir)
        leadBotId = try c.decode(String.self, forKey: .leadBotId)
        memberBotIds = try c.decodeIfPresent([String].self, forKey: .memberBotIds) ?? []
        status = try c.decodeIfPresent(ProjectStatus.self, forKey: .status) ?? .active
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        archivedAt = try c.decodeIfPresent(Date.self, forKey: .archivedAt)
    }
}

extension Project {
    /// 新建项目时默认目录的根路径
    public static let defaultDirectoryRoot = "~/Documents/LuluBot"

    /// 根据项目名称生成默认项目目录：清洗非法字符与路径穿越片段后拼接到默认根路径下
    public static func defaultDirectory(forName name: String) -> String {
        var cleaned = ""
        var lastWasSpace = false
        var lastWasHyphen = false
        for ch in name.trimmingCharacters(in: .whitespacesAndNewlines) {
            let isIllegal = ch == "/" || ch == "\\" || ch == ":" || ch.isNewline
                || ch.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
            if isIllegal {
                if !lastWasHyphen { cleaned.append("-") }
                lastWasHyphen = true
                lastWasSpace = false
            } else if ch.isWhitespace {
                if !lastWasSpace { cleaned.append(" ") }
                lastWasSpace = true
                lastWasHyphen = false
            } else {
                cleaned.append(ch)
                lastWasSpace = false
                lastWasHyphen = false
            }
        }
        // 去掉首尾的点、空白和连字符，避免生成 `.` / `..` 等路径穿越片段
        let trimSet = CharacterSet.whitespacesAndNewlines
            .union(CharacterSet(charactersIn: ".-"))
        let sanitized = cleaned.trimmingCharacters(in: trimSet)
        guard !sanitized.isEmpty else { return "" }
        return "\(defaultDirectoryRoot)/\(sanitized)"
    }
}

/// 看板卡片状态
public enum BoardCardStatus: String, Codable, Equatable, Sendable, CaseIterable {
    case todo
    case doing
    case blocked
    case done

    /// 进展清单展示排序：受阻 → 进行中 → 待办 → 已完成
    public var progressRank: Int {
        switch self {
        case .blocked: return 0
        case .doing: return 1
        case .todo: return 2
        case .done: return 3
        }
    }

    /// 状态展示文案（看板与项目列表摘要共用）
    public var title: String {
        switch self {
        case .blocked: return L("受阻", "Blocked")
        case .doing: return L("进行中", "Doing")
        case .todo: return L("待办", "Todo")
        case .done: return L("已完成", "Done")
        }
    }
}

/// 项目共享看板卡片（`ProjectBoardSummary` 中的派生投影）
public struct BoardCard: Codable, Equatable, Sendable, Identifiable {
    /// 用户作为看板操作者的保留 Bot ID（非真实 Bot，不跳转话题）
    public static let userActorId = "user"

    public let id: String
    public var rev: Int
    public var title: String
    public var status: BoardCardStatus
    public var ownerBotId: String
    public var threadId: String?
    public var result: String?
    /// 最近一次更新附带的说明（服务端由看板日志派生）
    public var note: String?
    /// 最近一次更新时间（服务端由看板日志派生）
    public var updatedAt: Date?
    public var artifacts: [String]

    public init(
        id: String,
        rev: Int = 1,
        title: String,
        status: BoardCardStatus = .todo,
        ownerBotId: String,
        threadId: String? = nil,
        result: String? = nil,
        note: String? = nil,
        updatedAt: Date? = nil,
        artifacts: [String] = []
    ) {
        self.id = id
        self.rev = rev
        self.title = title
        self.status = status
        self.ownerBotId = ownerBotId
        self.threadId = threadId
        self.result = result
        self.note = note
        self.updatedAt = updatedAt
        self.artifacts = artifacts
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case rev
        case title
        case status
        case ownerBotId
        case threadId
        case result
        case note
        case updatedAt
        case artifacts
    }

    /// 容错解码：缺省 `artifacts` 取空数组，旧服务端缺省 `note` / `updatedAt`
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        rev = try c.decodeIfPresent(Int.self, forKey: .rev) ?? 1
        title = try c.decode(String.self, forKey: .title)
        status = try c.decode(BoardCardStatus.self, forKey: .status)
        ownerBotId = try c.decode(String.self, forKey: .ownerBotId)
        threadId = try c.decodeIfPresent(String.self, forKey: .threadId)
        result = try c.decodeIfPresent(String.self, forKey: .result)
        note = try c.decodeIfPresent(String.self, forKey: .note)
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt)
        artifacts = try c.decodeIfPresent([String].self, forKey: .artifacts) ?? []
    }

    /// 单一摘要规则：已完成优先取非空 result 否则回退 note，其他状态取 note；空白或与标题相同视为无摘要
    public var displaySummary: String? {
        let candidate: String?
        if status == .done {
            let trimmedResult = result?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            candidate = trimmedResult.isEmpty ? note : result
        } else {
            candidate = note
        }
        guard let text = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty,
              text != title.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        return text
    }
}

/// 项目看板派生摘要（快照与 `projects` 事件下发，不含 `board.jsonl` 条目流）
public struct ProjectBoardSummary: Codable, Equatable, Sendable {
    public let projectId: String
    public var cards: [BoardCard]

    public init(projectId: String, cards: [BoardCard] = []) {
        self.projectId = projectId
        self.cards = cards
    }

    private enum CodingKeys: String, CodingKey {
        case projectId
        case cards
    }

    /// 容错解码：缺省 `cards` 取空数组
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        projectId = try c.decode(String.self, forKey: .projectId)
        cards = try c.decodeIfPresent([BoardCard].self, forKey: .cards) ?? []
    }
}

/// 项目管理 RPC 统一应答（对应服务端 `ProjectResult` JSON 结构）
public struct ProjectResult: Codable, Equatable, Sendable {
    public let project: Project
    /// 归档或写操作被阻塞的原因（预检时展示给用户确认）
    public let blockers: [String]
    /// 归档预检要求用户确认
    public let needsConfirm: Bool
    /// 项目已归档
    public let archived: Bool

    public init(
        project: Project,
        blockers: [String] = [],
        needsConfirm: Bool = false,
        archived: Bool = false
    ) {
        self.project = project
        self.blockers = blockers
        self.needsConfirm = needsConfirm
        self.archived = archived
    }

    private enum CodingKeys: String, CodingKey {
        case project
        case blockers
        case needsConfirm
        case archived
    }

    /// 容错解码：缺省 `blockers` 取空数组
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        project = try c.decode(Project.self, forKey: .project)
        blockers = try c.decodeIfPresent([String].self, forKey: .blockers) ?? []
        needsConfirm = try c.decodeIfPresent(Bool.self, forKey: .needsConfirm) ?? false
        archived = try c.decodeIfPresent(Bool.self, forKey: .archived) ?? false
    }
}
