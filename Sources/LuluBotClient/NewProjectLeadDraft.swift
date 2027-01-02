import LuluBotCore

/// 新建项目表单里的负责人选择：已有长期 Bot，或当场新建项目角色
public enum ProjectLeadChoice: Hashable, Sendable {
    case existing(String)
    case new
}

/// 「新建负责人」草稿（Mac 与 iOS 共用）：只选 Agent，名称按项目名自动生成，建好后可在 Bot 详情里改
public struct NewProjectLeadDraft: Equatable, Sendable {
    public var agentId: String?

    public init(agentId: String? = nil) {
        self.agentId = agentId
    }

    /// 默认名「<项目名>负责人」
    public static func defaultName(projectName: String) -> String {
        "\(projectName.trimmingCharacters(in: .whitespacesAndNewlines))负责人"
    }

    /// 线上 `newLead` 参数：项目名为空或未选 Agent 时为 nil
    public func request(projectName: String) -> NewProjectLead? {
        guard let agentId, !projectName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return NewProjectLead(name: Self.defaultName(projectName: projectName), agentId: agentId)
    }
}
