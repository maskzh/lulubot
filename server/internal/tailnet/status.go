package tailnet

import (
	"os"
	"strings"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// TailnetHostname 按 Lulu Bot 统一规则生成 tailnet 节点名：
// 转小写、去掉撇号（' 与 ’）、非 ASCII 字母数字切词并以连字符拼接、去重 lulubot 后追加 -lulubot。
func TailnetHostname(deviceName string) string {
	var words []string
	var cur strings.Builder
	for _, r := range strings.ToLower(deviceName) {
		if r == '\'' || r == '’' {
			continue
		}
		if (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') {
			cur.WriteRune(r)
		} else if cur.Len() > 0 {
			words = append(words, cur.String())
			cur.Reset()
		}
	}
	if cur.Len() > 0 {
		words = append(words, cur.String())
	}

	filtered := make([]string, 0, len(words)+1)
	for _, w := range words {
		if w != HostnameSuffix {
			filtered = append(filtered, w)
		}
	}
	filtered = append(filtered, HostnameSuffix)
	return strings.Join(filtered, "-")
}

// DefaultHostname 根据当前宿主机主机名生成默认 tailnet 节点名。
func DefaultHostname() string {
	host, err := os.Hostname()
	if err != nil {
		return HostnameSuffix
	}
	trimmed := strings.TrimSpace(host)
	if len(trimmed) > len(localHostSuffix) && strings.EqualFold(trimmed[len(trimmed)-len(localHostSuffix):], localHostSuffix) {
		trimmed = trimmed[:len(trimmed)-len(localHostSuffix)]
	}
	return TailnetHostname(trimmed)
}

// StatusDisabled 构造未启用状态。
func StatusDisabled() protocol.TailnetStatus {
	return protocol.TailnetStatus{State: protocol.TailnetStateDisabled}
}

// StatusStarting 构造启动中状态。
func StatusStarting() protocol.TailnetStatus {
	return protocol.TailnetStatus{State: protocol.TailnetStateStarting}
}

// StatusNeedsLogin 构造等待浏览器授权登录状态。
func StatusNeedsLogin(authURL string) protocol.TailnetStatus {
	u := authURL
	return protocol.TailnetStatus{State: protocol.TailnetStateNeedsLogin, AuthURL: &u}
}

// StatusFailed 构造启动或运行失败状态。
func StatusFailed(message string) protocol.TailnetStatus {
	m := message
	return protocol.TailnetStatus{State: protocol.TailnetStateFailed, Message: &m}
}

// StatusEqual 比较两个 TailnetStatus 是否完全一致。
func StatusEqual(a, b protocol.TailnetStatus) bool {
	if a.State != b.State {
		return false
	}
	if !strPtrEqual(a.AuthURL, b.AuthURL) || !strPtrEqual(a.DNSName, b.DNSName) ||
		!strPtrEqual(a.Address, b.Address) || !strPtrEqual(a.Relay, b.Relay) ||
		!strPtrEqual(a.Message, b.Message) {
		return false
	}
	if !intPtrEqual(a.PeerCount, b.PeerCount) {
		return false
	}
	if (a.KeyExpiry == nil) != (b.KeyExpiry == nil) {
		return false
	}
	if a.KeyExpiry != nil && !a.KeyExpiry.Time.Equal(b.KeyExpiry.Time) {
		return false
	}
	return true
}

func strPtrEqual(a, b *string) bool {
	if a == nil && b == nil {
		return true
	}
	if a == nil || b == nil {
		return false
	}
	return *a == *b
}

func intPtrEqual(a, b *int) bool {
	if a == nil && b == nil {
		return true
	}
	if a == nil || b == nil {
		return false
	}
	return *a == *b
}
