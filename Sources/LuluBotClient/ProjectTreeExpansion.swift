import Foundation
import LuluBotCore

/// 项目会话树展开状态（Mac 侧栏与 iOS 项目 Tab 共用）：用户手动切换过以用户为准；
/// 未切换过时活跃 / 归档中项目有会话才默认展开，已归档项目默认折叠
public struct ProjectTreeExpansion: Equatable, @unchecked Sendable {
    /// 用户手动切换过的展开状态（键为 `ProjectHomeRef.compositeKey`）
    private var overrides: [String: Bool] = [:]
    /// 本机存储（为空时只在内存中，不落盘）
    private let defaults: UserDefaults?

    /// UserDefaults 中保存手动展开状态的键名
    static let defaultsKey = "LuluBotProjectTreeExpansion"

    /// `persistsLocally` 为 true 时从 UserDefaults 恢复并在每次切换后写回；`suiteName` 仅供测试注入独立存储
    public init(persistsLocally: Bool = false, suiteName: String? = nil) {
        guard persistsLocally || suiteName != nil else {
            defaults = nil
            return
        }
        let store = suiteName.flatMap { UserDefaults(suiteName: $0) } ?? .standard
        defaults = store
        overrides = (store.data(forKey: Self.defaultsKey).flatMap { try? JSONDecoder().decode([String: Bool].self, from: $0) }) ?? [:]
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.overrides == rhs.overrides }

    /// 写回本机存储
    private func save() {
        guard let data = try? JSONEncoder().encode(overrides) else { return }
        defaults?.set(data, forKey: Self.defaultsKey)
    }

    /// 项目是否展开
    @MainActor
    public func isExpanded(_ home: ProjectHomeRef, in mirror: EngineMirror) -> Bool {
        if let override = overrides[home.compositeKey] { return override }
        guard mirror.project(id: home.projectId)?.status != .archived else { return false }
        return !mirror.projectWindowRows(projectId: home.projectId).isEmpty
    }

    /// 切换展开 / 折叠
    @MainActor
    public mutating func toggle(_ home: ProjectHomeRef, in mirror: EngineMirror) {
        overrides[home.compositeKey] = !isExpanded(home, in: mirror)
        save()
    }

    /// 确保展开（新建会话、打开项目会话或定位项目时）
    public mutating func expand(_ home: ProjectHomeRef) {
        overrides[home.compositeKey] = true
        save()
    }
}
