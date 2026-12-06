import Testing
@testable import LuluBotCore

@Suite("Tailscale 节点名：设备名 + lulubot")
struct TailnetHostnameTests {
    @Test("设备名转成小写、空格与符号换成连字符、去掉撇号与非英文字符，再接 -lulubot")
    func makesHostnameFromDeviceName() {
        #expect(TailnetHostname.make(deviceName: "MacBook Pro") == "macbook-pro-lulubot")
        #expect(TailnetHostname.make(deviceName: "iPhone") == "iphone-lulubot")
        #expect(TailnetHostname.make(deviceName: "Alice’s iPhone Air") == "alices-iphone-air-lulubot")
        #expect(TailnetHostname.make(deviceName: "郑的 MacBook  Pro (2)") == "macbook-pro-2-lulubot")
        #expect(TailnetHostname.make(deviceName: "鹿鹿") == "lulubot")
        #expect(TailnetHostname.make(deviceName: "") == "lulubot")
        // 设备名里已有 lulubot 时不重复
        #expect(TailnetHostname.make(deviceName: "LuluBot iPhone 17 Pro") == "iphone-17-pro-lulubot")
    }
}
