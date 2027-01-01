package node

import "tailscale.com/net/netmon"

// NotifyNetworkChange 由 App 在启动时与系统网络路径变化（WiFi / 蜂窝互切、断网恢复）时调用：
// 与官方 iOS 客户端一样把默认网卡告诉 netmon（默认网卡是进程级状态，节点未运行时也要记下），并让监视器立即重新检查，
// 节点随之重绑 UDP、重连控制面与 DERP。iOS 挂起后可能收回 netmon 监听路由用的 AF_ROUTE socket（tailscale#21353），不能只靠它发现切换。
func NotifyNetworkChange(mon *netmon.Monitor, ifName string) {
	netmon.UpdateLastKnownDefaultRouteInterface(ifName)
	if mon != nil {
		mon.InjectEvent()
	}
}
