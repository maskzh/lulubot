#if os(macOS)
import Foundation
import LuluBotClient
import Testing
@testable import LuluBot

@Suite("Mac 前台活跃与焦点窗口判定")
struct PresenceFocusPolicyTests {
    private let threadRef = ConversationRef(serverId: "local", conversationId: "thread-1")

    @Test("锁屏或息屏强制离线且不携带焦点会话")
    func lockedOrAsleepForcesInactive() {
        let state = PresenceFocusPolicy.resolve(
            appIsActive: true,
            screenLockedOrAsleep: true,
            hasVisibleWindow: true,
            keyWindowIsOwned: true,
            focusedCandidate: threadRef
        )
        #expect(state == .init(isActive: false, focusedConversation: nil))
    }

    @Test("非激活应用但本应用独立面板为关键窗口时仍视为前台活跃并保留焦点")
    func nonactivatingPanelCountsAsActive() {
        let state = PresenceFocusPolicy.resolve(
            appIsActive: false,
            screenLockedOrAsleep: false,
            hasVisibleWindow: true,
            keyWindowIsOwned: true,
            focusedCandidate: threadRef
        )
        #expect(state == .init(isActive: true, focusedConversation: threadRef))
    }

    @Test("应用退到后台且关键窗口不归属本应用时离线")
    func inactiveWithoutOwnedKeyWindowIsInactive() {
        let state = PresenceFocusPolicy.resolve(
            appIsActive: false,
            screenLockedOrAsleep: false,
            hasVisibleWindow: true,
            keyWindowIsOwned: false,
            focusedCandidate: threadRef
        )
        #expect(state == .init(isActive: false, focusedConversation: nil))
    }

    @Test("应用激活但无聚焦会话时保持活跃且焦点为空")
    func activeWithoutFocusedConversation() {
        let state = PresenceFocusPolicy.resolve(
            appIsActive: true,
            screenLockedOrAsleep: false,
            hasVisibleWindow: true,
            keyWindowIsOwned: true,
            focusedCandidate: nil
        )
        #expect(state == .init(isActive: true, focusedConversation: nil))
    }

    @Test("所有窗口隐藏后即使应用仍激活也立即离线并清空焦点")
    func hiddenWindowsForceInactive() {
        let state = PresenceFocusPolicy.resolve(
            appIsActive: true,
            screenLockedOrAsleep: false,
            hasVisibleWindow: false,
            keyWindowIsOwned: false,
            focusedCandidate: threadRef
        )
        #expect(state == .init(isActive: false, focusedConversation: nil))
    }

    @Test("宿主窗口沿 sheetParent 与 parent 递归解析")
    func resolvesHostWindowThroughSheetAndParent() {
        final class Node {
            let sheetParent: Node?
            let parent: Node?
            init(sheetParent: Node? = nil, parent: Node? = nil) {
                self.sheetParent = sheetParent
                self.parent = parent
            }
        }
        let root = Node()
        let childPanel = Node(parent: root)
        let sheet = Node(sheetParent: childPanel)
        let resolved = PresenceFocusPolicy.hostWindow(
            sheet,
            sheetParent: { $0.sheetParent },
            parent: { $0.parent }
        )
        #expect(resolved === root)

        // 仅 parent 链（无 sheetParent）同样解析到根宿主
        let plain = Node(parent: childPanel)
        #expect(PresenceFocusPolicy.hostWindow(plain, sheetParent: { $0.sheetParent }, parent: { $0.parent }) === root)
    }
}
#endif
