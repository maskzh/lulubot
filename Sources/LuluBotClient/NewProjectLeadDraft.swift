import LuluBotCore

/// 新建项目表单里的负责人选择：已有长期 Bot，或当场新建项目角色
public enum ProjectLeadChoice: Hashable, Sendable {
    case existing(String)
    case new
}

/// 「新建负责人」草稿（Mac 与 iOS 共用）：名称与「基于」——已有 Bot 作模板，或指定 Agent 的空白角色
public struct NewProjectLeadDraft: Equatable, Sendable {
    public enum Base: Hashable, Sendable {
        case template(botId: String)
        case blank(agentId: String)
    }

    public var name: String
    public var base: Base?

    public init(name: String = "", base: Base? = nil) {
        self.name = name
        self.base = base
    }

    public var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// 与现有 Bot 重名（本地预检，server 仍会兜底）
    public func isDuplicate(in bots: [Bot]) -> Bool {
        let target = trimmedName
        return !target.isEmpty && bots.contains { $0.name == target }
    }

    public func canSubmit(existingBots bots: [Bot]) -> Bool {
        !trimmedName.isEmpty && base != nil && !isDuplicate(in: bots)
    }

    /// 线上 `newLead` 参数：模板走 `templateBotId`，空白走 `agentId`
    public var request: NewProjectLead? {
        guard let base, !trimmedName.isEmpty else { return nil }
        switch base {
        case .template(let botId): return NewProjectLead(name: trimmedName, templateBotId: botId)
        case .blank(let agentId): return NewProjectLead(name: trimmedName, agentId: agentId)
        }
    }
}

extension EngineMirror {
    /// 新建负责人可作模板的 Bot（全局长期 Bot，不含项目角色）
    public var newLeadTemplates: [Bot] { longTermBots }

    /// 新建负责人的默认「基于」：优先第一个可新建的 Agent 空白角色，没有可用 Agent 时退回第一个模板 Bot
    public var defaultNewLeadBase: NewProjectLeadDraft.Base? {
        if let agent = creatableAgents.first { return .blank(agentId: agent.id) }
        return newLeadTemplates.first.map { .template(botId: $0.id) }
    }
}
