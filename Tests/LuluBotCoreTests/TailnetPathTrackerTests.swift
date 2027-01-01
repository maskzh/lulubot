import Testing
@testable import LuluBotCore

@Suite("iOS 内置 Tailscale：网络切换时通知节点重绑网卡")
struct TailnetPathTrackerTests {
    @Test("启动时的网卡也要上报（netmon 的默认网卡是进程级的），网卡没变的重复回调不再上报")
    func reportsStartupPathOnce() {
        var tracker = TailnetPathTracker()
        #expect(tracker.update(isSatisfied: true, interfaceName: "en0") == "en0")
        #expect(tracker.update(isSatisfied: true, interfaceName: "en0") == nil)
    }

    @Test("WiFi 切 5G、5G 切 WiFi 时返回新的默认网卡")
    func interfaceSwitchNotifies() {
        var tracker = TailnetPathTracker()
        _ = tracker.update(isSatisfied: true, interfaceName: "en0")
        #expect(tracker.update(isSatisfied: true, interfaceName: "pdp_ip0") == "pdp_ip0")
        #expect(tracker.update(isSatisfied: true, interfaceName: "en0") == "en0")
    }

    @Test("中途断网不通知，恢复时即使还是原网卡也通知")
    func recoveryAfterOfflineNotifies() {
        var tracker = TailnetPathTracker()
        _ = tracker.update(isSatisfied: true, interfaceName: "en0")
        #expect(tracker.update(isSatisfied: false, interfaceName: nil) == nil)
        #expect(tracker.update(isSatisfied: true, interfaceName: "en0") == "en0")
    }
}
