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

    @Test("未配置时按默认顺序全部启用，新目标追加到末尾并默认启用")
    func defaultResolution() {
        var prefs = ClientPreferences()
        let resolved = prefs.resolvedSelectionPopupTargets(available: refs)
        #expect(resolved.map(\.ref) == refs)
        #expect(resolved.allSatisfy { $0.isEnabled })

        prefs.selectionPopupTargets = [
            SelectionPopupTargetPreference(serverId: "local", conversationId: "b3", isEnabled: false)
        ]
        let reordered = prefs.resolvedSelectionPopupTargets(available: refs)
        #expect(reordered.map(\.ref) == [refs[2], refs[0], refs[1]])
        #expect(reordered.map(\.isEnabled) == [false, true, true])
    }

    @Test("切换单个目标开关并保持顺序")
    func toggleTarget() {
        var prefs = ClientPreferences()
        prefs.setSelectionPopupTarget(refs[1], enabled: false, available: refs)
        #expect(prefs.resolvedSelectionPopupTargets(available: refs).map(\.isEnabled) == [true, false, true])
        #expect(prefs.resolvedSelectionPopupTargets(available: refs).filter { $0.isEnabled }.map(\.ref) == [refs[0], refs[2]])

        prefs.setSelectionPopupTarget(refs[1], enabled: true, available: refs)
        #expect(prefs.resolvedSelectionPopupTargets(available: refs).allSatisfy { $0.isEnabled })
    }

    @Test("拖动排序：向后拖落到目标之后，向前拖落到目标之前，并保留开关状态")
    func moveTarget() {
        var prefs = ClientPreferences()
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
        prefs.setSelectionPopupTarget(remote, enabled: false, available: refs + [remote])

        let onlineOnly = Array(refs.prefix(2))
        prefs.setSelectionPopupTarget(refs[0], enabled: false, available: onlineOnly)
        #expect(prefs.selectionPopupTargets.contains(SelectionPopupTargetPreference(serverId: "remote-host", conversationId: "r1", isEnabled: false)))

        let restored = Array(refs.prefix(2) + [remote])
        let resolved = prefs.resolvedSelectionPopupTargets(available: restored)
        #expect(resolved.first { $0.ref == remote }?.isEnabled == false)
    }
}
