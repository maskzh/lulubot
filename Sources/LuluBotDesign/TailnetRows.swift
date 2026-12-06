import LuluBotCore
import SwiftUI

/// Tailscale 节点「连接」分组的各行：地址、登录过期、中继、可见设备数（Mac 独立节点与 iOS 内置节点共用）
public struct TailnetConnectionRows: View {
    let info: TailnetNodeInfo

    public init(info: TailnetNodeInfo) {
        self.info = info
    }

    public var body: some View {
        if let address = info.address { LabeledContent(L("地址", "Address"), value: address) }
        LabeledContent(L("登录过期", "Sign-In Expires"),
                       value: info.keyExpiry.map { $0.formatted(date: .abbreviated, time: .omitted) } ?? L("不过期", "Never"))
        if let relay = info.relay { LabeledContent(L("中继", "Relay"), value: relay) }
        if let peerCount = info.peerCount { LabeledContent(L("设备", "Devices"), value: L("\(peerCount) 台可见", "\(peerCount) visible")) }
    }
}
