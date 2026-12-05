import LuluBotCore

/// 新建群聊的表单状态（Mac 弹窗与 iOS 表单共用）：成员按勾选先后排列，决定群头像与默认群名的顺序
public struct GroupDraft: Equatable, Sendable {
    public var name = ""
    public private(set) var memberIds: [String] = []

    public init() {}

    public func isSelected(_ id: String) -> Bool { memberIds.contains(id) }

    /// 已选满时，未选的成员不可再选
    public func canToggle(_ id: String) -> Bool {
        isSelected(id) || memberIds.count < BotGroup.maxMembers
    }

    public mutating func toggle(_ id: String) {
        if isSelected(id) {
            memberIds.removeAll { $0 == id }
        } else if canToggle(id) {
            memberIds.append(id)
        }
    }

    public var isValid: Bool {
        (BotGroup.minMembers...BotGroup.maxMembers).contains(memberIds.count)
    }

    /// 群名输入框占位：未选成员时提示可选，选了以后显示默认群名
    public func namePlaceholder(bots: [Bot]) -> String {
        memberIds.isEmpty ? L("群名（可选）", "Group name (optional)") : GroupChat.defaultName(memberIds: memberIds, bots: bots)
    }
}
