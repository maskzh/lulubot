import Foundation
import LuluBotClient
import LuluBotCore
import Testing

@Suite("服务器配置规范化与展示名")
struct ServerProfileTests {
    private func profile(
        id: String,
        address: String,
        icon: ServerIcon = .laptop,
        displayName: String? = nil
    ) -> ServerProfile {
        ServerProfile(id: id, address: address, icon: icon, displayName: displayName)
    }

    @Test("列表规范化：trim 地址与名称、过滤无效地址、归一化 id 并按顺序去重")
    func normalizedProfiles() {
        let raw = [
            profile(id: "MAC.TS.NET.", address: "  Mac.tail.ts.net  ", displayName: "  我的 Mac  "),
            profile(id: "dup", address: "mac.tail.ts.net", displayName: "重复项"),
            profile(id: "empty-name", address: "studio.ts.net", displayName: "   "),
            profile(id: "default-name", address: "mini.tail.ts.net", displayName: "mini"),
            profile(id: "invalid", address: "   "),
            profile(id: "bad-port", address: "host:abc"),
            profile(id: "local", address: "local"),
            profile(id: "ip", address: " 100.64.0.2:7788 ", displayName: "办公室 Mac mini"),
        ]
        let result = ServerProfile.normalized(raw)
        #expect(result.map(\.id) == ["mac.tail.ts.net", "studio.ts.net", "mini.tail.ts.net", "local", "100.64.0.2:7788"])
        #expect(result.map(\.address) == [
            "Mac.tail.ts.net",
            "studio.ts.net",
            "mini.tail.ts.net",
            "local",
            "100.64.0.2:7788",
        ])
        #expect(result[0].displayName == "我的 Mac")
        #expect(result[1].displayName == nil)
        // 与默认展示名一致的名字归一化为未自定义
        #expect(result[2].displayName == nil)
        #expect(result[4].displayName == "办公室 Mac mini")

        let excludingLocal = ServerProfile.normalized(raw, excludingLocal: true)
        #expect(!excludingLocal.contains { $0.id == ServerIdentifier.local })
    }

    @Test("displayName 归一化：空串或填回默认名返回 nil，其余保留 trim 后值")
    func normalizedDisplayName() {
        let address = "mac-mini.tale.ts.net"
        #expect(ServerProfile.normalizedDisplayName(nil, address: address) == nil)
        #expect(ServerProfile.normalizedDisplayName("   ", address: address) == nil)
        #expect(ServerProfile.normalizedDisplayName("mac-mini", address: address) == nil)
        #expect(ServerProfile.normalizedDisplayName(" 书房 Mac  ", address: address) == "书房 Mac")
    }

    @Test("展示名解析：本机固定本地化名称，远程自定义名优先，否则回退地址推断的默认名")
    func displayTitle() {
        let profiles = [
            profile(id: "mac.tail.ts.net", address: "mac.tail.ts.net", displayName: "书房 Mac"),
            profile(id: "mini.tail.ts.net", address: "mini.tail.ts.net", displayName: "mini"),
        ]
        #expect(ServerProfile.displayTitle(for: ServerIdentifier.local, profiles: profiles) == L("本机", "Local"))
        #expect(ServerProfile.displayTitle(for: "mac.tail.ts.net", profiles: profiles) == "书房 Mac")
        #expect(ServerProfile.displayTitle(for: "mini.tail.ts.net", profiles: profiles) == "mini")
        #expect(ServerProfile.displayTitle(for: "  Other.TS.NET. ", profiles: profiles) == "other")
        // 尚未加入配置的已发现服务器可传入暂存名
        #expect(ServerProfile.displayTitle(
            for: "studio.ts.net",
            profiles: profiles,
            pendingDisplayName: "客厅 Mac"
        ) == "客厅 Mac")
        #expect(ServerProfile.displayTitle(
            for: "studio.ts.net",
            profiles: profiles,
            pendingDisplayName: "studio"
        ) == "studio")
    }
}
