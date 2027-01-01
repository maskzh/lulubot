package node

import (
	"testing"
	"time"

	"tailscale.com/net/netmon"
	"tailscale.com/util/eventbus"
)

// 网络切换通知：记下新的默认网卡并让网络监视器立即重新检查，触发节点重绑
func TestNotifyNetworkChangeTriggersMonitor(t *testing.T) {
	bus := eventbus.New()
	defer bus.Close()
	mon, err := netmon.New(bus, t.Logf)
	if err != nil {
		t.Fatal(err)
	}
	defer mon.Close()
	changed := make(chan struct{}, 1)
	unregister := mon.RegisterChangeCallback(func(*netmon.ChangeDelta) {
		select {
		case changed <- struct{}{}:
		default:
		}
	})
	defer unregister()
	mon.Start()

	NotifyNetworkChange(mon, "en0")

	select {
	case <-changed:
	case <-time.After(5 * time.Second):
		t.Fatal("网络监视器没有收到切换通知")
	}
	if got, err := netmon.OSDefaultRoute(); err != nil || got.InterfaceName != "en0" {
		t.Fatalf("默认网卡未更新：%+v %v", got, err)
	}
}
