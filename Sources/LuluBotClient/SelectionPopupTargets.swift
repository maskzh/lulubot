import Foundation
import LuluBotCore

/// 划词浮条目标解析结果：跨服会话引用与是否显示
public struct ResolvedSelectionPopupTarget: Equatable, Sendable, Identifiable {
    public let ref: ConversationRef
    public var isEnabled: Bool

    public var id: String { ref.compositeKey }

    public init(ref: ConversationRef, isEnabled: Bool) {
        self.ref = ref
        self.isEnabled = isEnabled
    }
}

public extension ClientPreferences {
    /// 按偏好顺序整理可用目标：已配置项保持配置顺序与开关状态，未配置的新目标按默认顺序追加到末尾并默认关闭
    func resolvedSelectionPopupTargets(available: [ConversationRef]) -> [ResolvedSelectionPopupTarget] {
        let availableSet = Set(available)
        var seen: Set<ConversationRef> = []
        var resolved: [ResolvedSelectionPopupTarget] = []
        for preference in selectionPopupTargets {
            let ref = ConversationRef(serverId: preference.serverId, conversationId: preference.conversationId)
            guard availableSet.contains(ref), seen.insert(ref).inserted else { continue }
            resolved.append(ResolvedSelectionPopupTarget(ref: ref, isEnabled: preference.isEnabled))
        }
        for ref in available where seen.insert(ref).inserted {
            resolved.append(ResolvedSelectionPopupTarget(ref: ref, isEnabled: false))
        }
        return resolved
    }

    /// 首次启动引导创建 Lead 后启用其划词浮条显示：仅当尚无任何目标配置时写入，已有配置时不覆盖
    mutating func enableInitialSelectionPopupTargetIfNeeded(_ ref: ConversationRef) {
        guard selectionPopupTargets.isEmpty else { return }
        selectionPopupTargets = [
            SelectionPopupTargetPreference(serverId: ref.serverId, conversationId: ref.conversationId, isEnabled: true)
        ]
    }

    /// 写入当前可用目标的顺序与开关（保留当前不在线的服务器目标配置，避免临时断连丢失）
    mutating func setSelectionPopupTargets(_ targets: [ResolvedSelectionPopupTarget], available: [ConversationRef]) {
        let availableSet = Set(available)
        let configured = targets.map {
            SelectionPopupTargetPreference(serverId: $0.ref.serverId, conversationId: $0.ref.conversationId, isEnabled: $0.isEnabled)
        }
        let stale = selectionPopupTargets.filter {
            !availableSet.contains(ConversationRef(serverId: $0.serverId, conversationId: $0.conversationId))
        }
        selectionPopupTargets = configured + stale
    }

    /// 切换单个目标是否显示在划词浮条中
    mutating func setSelectionPopupTarget(_ ref: ConversationRef, enabled: Bool, available: [ConversationRef]) {
        var targets = resolvedSelectionPopupTargets(available: available)
        guard let index = targets.firstIndex(where: { $0.ref == ref }) else { return }
        targets[index].isEnabled = enabled
        setSelectionPopupTargets(targets, available: available)
    }

    /// 拖动调整顺序：把 source 移到 destination 的位置（source 在前时落到其后，在后时落到其前）
    mutating func moveSelectionPopupTarget(_ source: ConversationRef, to destination: ConversationRef, available: [ConversationRef]) {
        guard source != destination else { return }
        var targets = resolvedSelectionPopupTargets(available: available)
        guard let from = targets.firstIndex(where: { $0.ref == source }),
              let to = targets.firstIndex(where: { $0.ref == destination }) else { return }
        let moved = targets.remove(at: from)
        targets.insert(moved, at: min(to, targets.count))
        setSelectionPopupTargets(targets, available: available)
    }
}
