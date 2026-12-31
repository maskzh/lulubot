import Foundation
import LuluBotCore

/// 项目列表排序纯逻辑（Mac 与 iOS 共用）
public enum ProjectSorting {
    /// 参与排序的项目元数据
    public struct SortKey: Sendable {
        public let id: String
        public let name: String
        public let createdAt: Date
        public let lastActiveAt: Date?

        public init(id: String, name: String, createdAt: Date, lastActiveAt: Date?) {
            self.id = id
            self.name = name
            self.createdAt = createdAt
            self.lastActiveAt = lastActiveAt
        }
    }

    /// 按指定排序方式对项目列表排序
    public static func sort<T>(
        _ items: [T],
        order: ProjectSortOrder,
        key: (T) -> SortKey
    ) -> [T] {
        let entries = items.map { (item: $0, key: key($0)) }
        return entries.sorted { lhs, rhs in
            switch order {
            case .recentActivity:
                switch (lhs.key.lastActiveAt, rhs.key.lastActiveAt) {
                case let (l?, r?) where l != r:
                    return l > r
                case (_?, nil):
                    return true
                case (nil, _?):
                    return false
                default:
                    break
                }
                if lhs.key.createdAt != rhs.key.createdAt {
                    return lhs.key.createdAt > rhs.key.createdAt
                }
                return lhs.key.id < rhs.key.id
            case .createdAt:
                if lhs.key.createdAt != rhs.key.createdAt {
                    return lhs.key.createdAt > rhs.key.createdAt
                }
                return lhs.key.id < rhs.key.id
            case .name:
                let cmp = lhs.key.name.localizedStandardCompare(rhs.key.name)
                if cmp != .orderedSame {
                    return cmp == .orderedAscending
                }
                if lhs.key.createdAt != rhs.key.createdAt {
                    return lhs.key.createdAt > rhs.key.createdAt
                }
                return lhs.key.id < rhs.key.id
            }
        }.map(\.item)
    }
}
