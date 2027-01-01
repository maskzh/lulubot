package node

import "tailscale.com/net/netmon"

// NotifyNetworkChange 由 App 在系统网络路径变化（WiFi / 蜂窝互切、断网恢复）时调用：
// 与官方 iOS 客户端一样把新的默认网卡告诉 netmon，并让监视器立即重新检查，节点随之重绑 UDP、重连控制面与 DERP。
// iOS 上 netmon 依赖 App 侧 NWPathMonitor 推送默认网卡（见 tailscale defaultroute_darwin.go），不通知时节点会继续用旧网卡上已失效的连接。
func NotifyNetworkChange(mon *netmon.Monitor, ifName string) {
	netmon.UpdateLastKnownDefaultRouteInterface(ifName)
	if mon != nil {
		mon.InjectEvent()
	}
}
