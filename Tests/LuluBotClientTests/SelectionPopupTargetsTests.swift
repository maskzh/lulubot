import Foundation
import Testing
import LuluBotCore
@testable import LuluBotClient

@Suite("划词浮条目标配置")
struct SelectionPopupTargetsTests {
    private let refs = [
        ConversationRef(serverId: "local", conversationId: "b1"),
        ConversationRef(serverId: "local", conversationId: "b2"),
        ConversationRef(serverId: "local", conversationId: "b3"),
    ]

    @Test("未配置时全部默认关闭，新目标追加到末尾并默认关闭")
    func defaultResolution() {
        var prefs = ClientPreferences()
        let resolved = prefs.resolvedSelectionPopupTargets(available: refs)
        #expect(resolved.map(\.ref) == refs)
        #expect(resolved.allSatisfy { !$0.isEnabled })
        #expect(SelectionPopupTargetPreference(serverId: "local", conversationId: "b1").isEnabled == false)

        prefs.selectionPopupTargets = [
            SelectionPopupTargetPreference(serverId: "local", conversationId: "b3", isEnabled: true)
        ]
        let reordered = prefs.resolvedSelectionPopupTargets(available: refs)
        #expect(reordered.map(\.ref) == [refs[2], refs[0], refs[1]])
        #expect(reordered.map(\.isEnabled) == [true, false, false])
    }

    @Test("首次引导仅空配置时启用目标，再次调用不覆盖，后续新增目标仍默认关闭")
    func enableInitialTarget() {
        var prefs = ClientPreferences()
        prefs.enableInitialSelectionPopupTargetIfNeeded(refs[0])
        #expect(prefs.selectionPopupTargets == [
            SelectionPopupTargetPreference(serverId: "local", conversationId: "b1", isEnabled: true)
        ])

        // 已有配置时再次调用不覆盖
        prefs.enableInitialSelectionPopupTargetIfNeeded(refs[1])
        #expect(prefs.selectionPopupTargets == [
            SelectionPopupTargetPreference(serverId: "local", conversationId: "b1", isEnabled: true)
        ])
        #expect(prefs.resolvedSelectionPopupTargets(available: refs).map(\.isEnabled) == [true, false, false])

        // 用户关闭初始目标后再次调用也不重新开启
        prefs.setSelectionPopupTarget(refs[0], enabled: false, available: refs)
        prefs.enableInitialSelectionPopupTargetIfNeeded(refs[0])
        #expect(prefs.resolvedSelectionPopupTargets(available: refs).map(\.isEnabled) == [false, false, false])
    }

    @Test("切换单个目标开关并保持顺序")
    func toggleTarget() {
        var prefs = ClientPreferences()
        prefs.enableInitialSelectionPopupTargetIfNeeded(refs[0])
        prefs.setSelectionPopupTarget(refs[1], enabled: true, available: refs)
        #expect(prefs.resolvedSelectionPopupTargets(available: refs).map(\.isEnabled) == [true, true, false])
        #expect(prefs.resolvedSelectionPopupTargets(available: refs).filter { $0.isEnabled }.map(\.ref) == [refs[0], refs[1]])

        prefs.setSelectionPopupTarget(refs[0], enabled: false, available: refs)
        #expect(prefs.resolvedSelectionPopupTargets(available: refs).map(\.isEnabled) == [false, true, false])
        #expect(prefs.resolvedSelectionPopupTargets(available: refs).filter { $0.isEnabled }.map(\.ref) == [refs[1]])

        prefs.setSelectionPopupTarget(refs[1], enabled: false, available: refs)
        #expect(prefs.resolvedSelectionPopupTargets(available: refs).allSatisfy { !$0.isEnabled })
    }

    @Test("拖动排序：向后拖落到目标之后，向前拖落到目标之前，并保留开关状态")
    func moveTarget() {
        var prefs = ClientPreferences()
        prefs.selectionPopupTargets = refs.map {
            SelectionPopupTargetPreference(serverId: $0.serverId, conversationId: $0.conversationId, isEnabled: true)
        }
        prefs.setSelectionPopupTarget(refs[1], enabled: false, available: refs)

        prefs.moveSelectionPopupTarget(refs[0], to: refs[2], available: refs)
        #expect(prefs.resolvedSelectionPopupTargets(available: refs).map(\.ref) == [refs[1], refs[2], refs[0]])
        #expect(prefs.resolvedSelectionPopupTargets(available: refs).map(\.isEnabled) == [false, true, true])

        prefs.moveSelectionPopupTarget(refs[0], to: refs[1], available: refs)
        #expect(prefs.resolvedSelectionPopupTargets(available: refs).map(\.ref) == [refs[0], refs[1], refs[2]])
        #expect(prefs.resolvedSelectionPopupTargets(available: refs).map(\.isEnabled) == [true, false, true])
    }

    @Test("临时离线的服务器目标配置会保留")
    func preservesOfflineTargets() {
        var prefs = ClientPreferences()
        let remote = ConversationRef(serverId: "remote-host", conversationId: "r1")
        prefs.setSelectionPopupTarget(remote, enabled: true, available: refs + [remote])

        let onlineOnly = Array(refs.prefix(2))
        prefs.setSelectionPopupTarget(refs[0], enabled: true, available: onlineOnly)
        #expect(prefs.selectionPopupTargets.contains(SelectionPopupTargetPreference(serverId: "remote-host", conversationId: "r1", isEnabled: true)))

        let restored = Array(refs.prefix(2) + [remote])
        let resolved = prefs.resolvedSelectionPopupTargets(available: restored)
        #expect(resolved.first { $0.ref == remote }?.isEnabled == true)
        #expect(resolved.first { $0.ref == refs[0] }?.isEnabled == true)
        #expect(resolved.first { $0.ref == refs[1] }?.isEnabled == false)
    }
}
