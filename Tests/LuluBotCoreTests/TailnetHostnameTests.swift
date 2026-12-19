import Foundation
import Testing
@testable import LuluBotCore

@Suite("Tailscale 节点名：设备名 + lulubot")
struct TailnetHostnameTests {
    @Test("设备名转成小写、空格与符号换成连字符、去掉撇号与非英文字符，再接 -lulubot")
    func makesHostnameFromDeviceName() {
        #expect(TailnetHostname.make(deviceName: "MacBook Pro") == "macbook-pro-lulubot")
        #expect(TailnetHostname.make(deviceName: "iPhone") == "iphone-lulubot")
        #expect(TailnetHostname.make(deviceName: "Alice’s iPhone Air") == "alices-iphone-air-lulubot")
        #expect(TailnetHostname.make(deviceName: "小明的 MacBook  Pro (2)") == "macbook-pro-2-lulubot")
        #expect(TailnetHostname.make(deviceName: "鹿鹿") == "lulubot")
        #expect(TailnetHostname.make(deviceName: "") == "lulubot")
        // 设备名里已有 lulubot 时不重复
        #expect(TailnetHostname.make(deviceName: "LuluBot iPhone 17 Pro") == "iphone-17-pro-lulubot")
    }
}

@Suite("iOS 服务端自动选择")
struct TailnetAutoSelectTests {
    private let mac = TailnetPeer(name: "macbook-pro-lulubot", dnsName: "macbook-pro-lulubot.x.ts.net", online: true)
    private let mini = TailnetPeer(name: "mac-mini-lulubot", dnsName: "mac-mini-lulubot.x.ts.net", online: true)

    @Test("还没选过服务端且只找到一台时自动选它")
    func selectsOnlyServerOnFirstUse() {
        #expect(TailnetPeer.autoSelected(from: [mac], currentAddress: "") == mac)
    }

    @Test("已经选过、找到多台或一台都没有时不自动选")
    func leavesChoiceToUser() {
        #expect(TailnetPeer.autoSelected(from: [mac], currentAddress: "mac-mini-lulubot.x.ts.net") == nil)
        #expect(TailnetPeer.autoSelected(from: [mac, mini], currentAddress: "") == nil)
        #expect(TailnetPeer.autoSelected(from: [], currentAddress: "") == nil)
    }
}

@Suite("iOS 服务端详情行")
struct TailnetPeerDetailTests {
    @Test("系统、地址与连接路径用 · 连起来，缺的项跳过")
    func joinsKnownFields() {
        let direct = TailnetPeer(name: "mac", dnsName: "mac.x.ts.net", address: "100.96.107.116", online: true, os: "macOS", direct: true, relay: "aliyun-hz")
        #expect(direct.detail == L("macOS · 100.96.107.116 · 直连", "macOS · 100.96.107.116 · Direct"))
        let relayed = TailnetPeer(name: "mac", dnsName: "mac.x.ts.net", online: true, os: "macOS", direct: false, relay: "aliyun-hz")
        #expect(relayed.detail == L("macOS · 经 aliyun-hz 中继", "macOS · Relayed via aliyun-hz"))
        #expect(TailnetPeer(name: "mac", dnsName: "mac.x.ts.net", online: true).detail == nil)
    }

    @Test("解析节点库返回的设备 JSON")
    func decodesPeerJSON() throws {
        let json = #"{"name":"mac","dnsName":"mac.x.ts.net","address":"100.96.107.116","online":true,"os":"macOS","direct":true,"relay":"aliyun-hz"}"#
        let peer = try JSONDecoder().decode(TailnetPeer.self, from: Data(json.utf8))
        #expect(peer.os == "macOS" && peer.direct == true && peer.relay == "aliyun-hz")
    }
}
