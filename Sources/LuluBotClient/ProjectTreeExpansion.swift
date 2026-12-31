import LuluBotCore

/// 项目会话树展开状态（Mac 侧栏与 iOS 项目 Tab 共用）：用户手动切换过以用户为准；
/// 未切换过时活跃 / 归档中项目有会话才默认展开，已归档项目默认折叠
public struct ProjectTreeExpansion: Equatable, Sendable {
    /// 用户手动切换过的展开状态（键为 `ProjectHomeRef.compositeKey`）
    private var overrides: [String: Bool] = [:]

    public init() {}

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
    }

    /// 确保展开（新建会话、打开项目会话或定位项目时）
    public mutating func expand(_ home: ProjectHomeRef) {
        overrides[home.compositeKey] = true
    }
}
