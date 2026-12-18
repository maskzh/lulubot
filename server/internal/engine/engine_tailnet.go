package engine

import (
	"context"
	"fmt"
	"strings"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/tailnet"
)

// SetTailnetController 注入或替换内嵌 Tailscale 节点控制器（供服务装配阶段绑定主 HTTP Handler 后挂载）。
func (e *Engine) SetTailnetController(ctrl tailnet.Controller) {
	e.tailnetMu.Lock()
	e.tailnetCtrl = ctrl
	e.tailnetMu.Unlock()
}

// effectiveTailnetHostname 返回生效的 tailnet 节点名（优先使用显式配置，否则按宿主机名生成）。
func (e *Engine) effectiveTailnetHostname() string {
	if name := strings.TrimSpace(e.tailnetHostname); name != "" {
		return name
	}
	return tailnet.DefaultHostname()
}

// applyTailnetSetting 按当前远程访问设置与 CLI 强制开关自动启停内嵌 Tailscale 节点。
func (e *Engine) applyTailnetSetting() {
	var enableRemote bool
	if !e.doSync(func() {
		enableRemote = e.serverSettings.EnableRemoteAccess
	}) {
		return
	}
	enabled := e.forceEnableTailnet || enableRemote

	e.tailnetMu.Lock()
	ctrl := e.tailnetCtrl
	e.tailnetMu.Unlock()
	if ctrl == nil {
		return
	}

	if enabled {
		if err := ctrl.Start(e.effectiveTailnetHostname()); err != nil {
			e.doAsync(func() {
				e.toastLocked(fmt.Sprintf("远程访问节点启动失败：%v", err), "")
			})
		}
		return
	}
	_ = ctrl.Stop()
}

// stopTailnet 在服务停机时优雅停止内嵌 Tailscale 节点。
func (e *Engine) stopTailnet() {
	e.tailnetMu.Lock()
	ctrl := e.tailnetCtrl
	e.tailnetMu.Unlock()
	if ctrl != nil {
		_ = ctrl.Stop()
	}
}

// tailnetStatus 查询内嵌 Tailscale 节点的当前状态。
func (e *Engine) tailnetStatus() protocol.TailnetStatus {
	e.tailnetMu.Lock()
	ctrl := e.tailnetCtrl
	e.tailnetMu.Unlock()
	if ctrl == nil {
		return tailnet.StatusDisabled()
	}
	return ctrl.Status()
}

// tailnetPeers 查询内嵌 Tailscale 节点看到的其他 tailnet 设备。
func (e *Engine) tailnetPeers(ctx context.Context) []protocol.TailnetPeer {
	e.tailnetMu.Lock()
	ctrl := e.tailnetCtrl
	e.tailnetMu.Unlock()
	if ctrl == nil {
		return []protocol.TailnetPeer{}
	}
	if peers := ctrl.Peers(ctx); peers != nil {
		return peers
	}
	return []protocol.TailnetPeer{}
}

// tailnetLogout 注销当前 Tailscale 节点登录态并自动重新拉起等待登录。
func (e *Engine) tailnetLogout() error {
	e.tailnetMu.Lock()
	ctrl := e.tailnetCtrl
	e.tailnetMu.Unlock()
	if ctrl == nil {
		return nil
	}
	return ctrl.Logout()
}
