package protocol

import (
	"encoding/json"
	"fmt"
)

// IM 连接状态枚举标签常量。
const (
	// IMStateDisconnected IM 渠道未连接。
	IMStateDisconnected = "disconnected"
	// IMStateConnecting IM 渠道正在建立连接。
	IMStateConnecting = "connecting"
	// IMStateConnected IM 渠道已连接。
	IMStateConnected = "connected"
	// IMStateFailed IM 渠道连接失败。
	IMStateFailed = "failed"
)

// IMConnectionState 单个 IM 渠道的连接运行态带标签联合体。
type IMConnectionState struct {
	State          string  `json:"state"`
	BotDisplayName *string `json:"botDisplayName,omitempty"`
	Message        *string `json:"message,omitempty"`
}

// MarshalJSON 按状态标签编码 IMConnectionState，过滤无关字段。
func (s IMConnectionState) MarshalJSON() ([]byte, error) {
	type wire struct {
		State          string  `json:"state"`
		BotDisplayName *string `json:"botDisplayName,omitempty"`
		Message        *string `json:"message,omitempty"`
	}
	switch s.State {
	case IMStateConnecting:
		return json.Marshal(wire{State: IMStateConnecting})
	case IMStateConnected:
		return json.Marshal(wire{State: IMStateConnected, BotDisplayName: s.BotDisplayName})
	case IMStateFailed:
		msg := ""
		if s.Message != nil {
			msg = *s.Message
		}
		return json.Marshal(wire{State: IMStateFailed, Message: &msg})
	default:
		return json.Marshal(wire{State: IMStateDisconnected})
	}
}

// UnmarshalJSON 解码 IMConnectionState，未知状态回退为 disconnected。
func (s *IMConnectionState) UnmarshalJSON(data []byte) error {
	var raw struct {
		State          string  `json:"state"`
		BotDisplayName *string `json:"botDisplayName"`
		Message        *string `json:"message"`
	}
	if err := json.Unmarshal(data, &raw); err != nil {
		return err
	}
	switch raw.State {
	case IMStateDisconnected:
		*s = IMConnectionState{State: IMStateDisconnected}
	case IMStateConnecting:
		*s = IMConnectionState{State: IMStateConnecting}
	case IMStateConnected:
		*s = IMConnectionState{State: IMStateConnected, BotDisplayName: raw.BotDisplayName}
	case IMStateFailed:
		msg := ""
		if raw.Message != nil {
			msg = *raw.Message
		}
		*s = IMConnectionState{State: IMStateFailed, Message: &msg}
	default:
		*s = IMConnectionState{State: IMStateDisconnected}
	}
	return nil
}

// Tailnet 节点状态枚举标签常量。
const (
	// TailnetStateDisabled 独立 Tailscale 节点未启用。
	TailnetStateDisabled = "disabled"
	// TailnetStateStarting 独立 Tailscale 节点启动中。
	TailnetStateStarting = "starting"
	// TailnetStateNeedsLogin 独立 Tailscale 节点等待浏览器登录授权。
	TailnetStateNeedsLogin = "needsLogin"
	// TailnetStateRunning 独立 Tailscale 节点已上线运行中。
	TailnetStateRunning = "running"
	// TailnetStateFailed 独立 Tailscale 节点启动或连接失败。
	TailnetStateFailed = "failed"
	// tailnetStateError 兼容辅助进程输出的 error 错误状态名。
	tailnetStateError = "error"
)

// TailnetStatus Tailscale 节点状态带标签联合体。
type TailnetStatus struct {
	State     string     `json:"state"`
	AuthURL   *string    `json:"authURL,omitempty"`
	DNSName   *string    `json:"dnsName,omitempty"`
	Address   *string    `json:"address,omitempty"`
	KeyExpiry *Timestamp `json:"keyExpiry,omitempty"`
	Relay     *string    `json:"relay,omitempty"`
	PeerCount *int       `json:"peerCount,omitempty"`
	Message   *string    `json:"message,omitempty"`
}

// MarshalJSON 按节点状态编码 TailnetStatus。
func (s TailnetStatus) MarshalJSON() ([]byte, error) {
	type wire struct {
		State     string     `json:"state"`
		AuthURL   *string    `json:"authURL,omitempty"`
		DNSName   *string    `json:"dnsName,omitempty"`
		Address   *string    `json:"address,omitempty"`
		KeyExpiry *Timestamp `json:"keyExpiry,omitempty"`
		Relay     *string    `json:"relay,omitempty"`
		PeerCount *int       `json:"peerCount,omitempty"`
		Message   *string    `json:"message,omitempty"`
	}
	switch s.State {
	case TailnetStateStarting:
		return json.Marshal(wire{State: TailnetStateStarting})
	case TailnetStateNeedsLogin:
		authURL := ""
		if s.AuthURL != nil {
			authURL = *s.AuthURL
		}
		return json.Marshal(wire{State: TailnetStateNeedsLogin, AuthURL: &authURL})
	case TailnetStateRunning:
		dnsName := ""
		if s.DNSName != nil {
			dnsName = *s.DNSName
		}
		return json.Marshal(wire{
			State:     TailnetStateRunning,
			DNSName:   &dnsName,
			Address:   s.Address,
			KeyExpiry: s.KeyExpiry,
			Relay:     s.Relay,
			PeerCount: s.PeerCount,
		})
	case TailnetStateFailed, tailnetStateError:
		msg := ""
		if s.Message != nil {
			msg = *s.Message
		}
		return json.Marshal(wire{State: TailnetStateFailed, Message: &msg})
	default:
		return json.Marshal(wire{State: TailnetStateDisabled})
	}
}

// UnmarshalJSON 解码 TailnetStatus，同时兼容 state="error" 并对未知状态回退为 disabled。
func (s *TailnetStatus) UnmarshalJSON(data []byte) error {
	var raw struct {
		State     string     `json:"state"`
		AuthURL   *string    `json:"authURL"`
		DNSName   *string    `json:"dnsName"`
		Address   *string    `json:"address"`
		KeyExpiry *Timestamp `json:"keyExpiry"`
		Relay     *string    `json:"relay"`
		PeerCount *int       `json:"peerCount"`
		Message   *string    `json:"message"`
	}
	if err := json.Unmarshal(data, &raw); err != nil {
		return err
	}
	switch raw.State {
	case TailnetStateDisabled:
		*s = TailnetStatus{State: TailnetStateDisabled}
	case TailnetStateStarting:
		*s = TailnetStatus{State: TailnetStateStarting}
	case TailnetStateNeedsLogin:
		if raw.AuthURL == nil {
			return fmt.Errorf("TailnetStatus needsLogin 缺少 authURL 字段")
		}
		*s = TailnetStatus{State: TailnetStateNeedsLogin, AuthURL: raw.AuthURL}
	case TailnetStateRunning:
		if raw.DNSName == nil {
			return fmt.Errorf("TailnetStatus running 缺少 dnsName 字段")
		}
		*s = TailnetStatus{
			State:     TailnetStateRunning,
			DNSName:   raw.DNSName,
			Address:   raw.Address,
			KeyExpiry: raw.KeyExpiry,
			Relay:     raw.Relay,
			PeerCount: raw.PeerCount,
		}
	case TailnetStateFailed, tailnetStateError:
		msg := ""
		if raw.Message != nil {
			msg = *raw.Message
		}
		*s = TailnetStatus{State: TailnetStateFailed, Message: &msg}
	default:
		*s = TailnetStatus{State: TailnetStateDisabled}
	}
	return nil
}

// TailnetPeer tailnet 里的其他设备信息（与客户端 TailnetPeer 字段对齐）。
type TailnetPeer struct {
	Name    string  `json:"name"`
	DNSName string  `json:"dnsName"`
	Address *string `json:"address,omitempty"`
	Online  bool    `json:"online"`
	OS      *string `json:"os,omitempty"`
	Direct  *bool   `json:"direct,omitempty"`
	Relay   *string `json:"relay,omitempty"`
}

// 子代理计时态类型常量。
const (
	// SubagentElapsedWorking 子代理正在工作中（从 since 开始计时）。
	SubagentElapsedWorking = "working"
	// SubagentElapsedStopped 子代理本轮已停止（固定耗时 seconds 秒）。
	SubagentElapsedStopped = "stopped"
)

// SubagentElapsed 子代理运行耗时带标签联合体。
type SubagentElapsed struct {
	Type    string     `json:"type"`
	Since   *Timestamp `json:"since,omitempty"`
	Seconds *int       `json:"seconds,omitempty"`
}

// MarshalJSON 按类型标签编码 SubagentElapsed。
func (e SubagentElapsed) MarshalJSON() ([]byte, error) {
	type wire struct {
		Type    string     `json:"type"`
		Since   *Timestamp `json:"since,omitempty"`
		Seconds *int       `json:"seconds,omitempty"`
	}
	switch e.Type {
	case SubagentElapsedWorking:
		if e.Since == nil {
			return nil, fmt.Errorf("SubagentElapsed working 缺少 since 字段")
		}
		return json.Marshal(wire{Type: SubagentElapsedWorking, Since: e.Since})
	case SubagentElapsedStopped:
		sec := 0
		if e.Seconds != nil {
			sec = *e.Seconds
		}
		return json.Marshal(wire{Type: SubagentElapsedStopped, Seconds: &sec})
	default:
		return nil, fmt.Errorf("未知的 SubagentElapsed 类型：%q", e.Type)
	}
}

// UnmarshalJSON 解码 SubagentElapsed。
func (e *SubagentElapsed) UnmarshalJSON(data []byte) error {
	var raw struct {
		Type    string     `json:"type"`
		Since   *Timestamp `json:"since"`
		Seconds *int       `json:"seconds"`
	}
	if err := json.Unmarshal(data, &raw); err != nil {
		return err
	}
	switch raw.Type {
	case SubagentElapsedWorking:
		if raw.Since == nil {
			return fmt.Errorf("SubagentElapsed working 缺少 since 字段")
		}
		*e = SubagentElapsed{Type: SubagentElapsedWorking, Since: raw.Since}
	case SubagentElapsedStopped:
		if raw.Seconds == nil {
			return fmt.Errorf("SubagentElapsed stopped 缺少 seconds 字段")
		}
		*e = SubagentElapsed{Type: SubagentElapsedStopped, Seconds: raw.Seconds}
	default:
		return fmt.Errorf("未知的 SubagentElapsed 类型：%q", raw.Type)
	}
	return nil
}

// 客户端通知类型常量。
const (
	// NotifyKindReply Bot 正式回复通知。
	NotifyKindReply = "reply"
	// NotifyKindProactivePost Bot 主动推送消息通知（不带 task_id 的 post，如定时任务播报）。
	NotifyKindProactivePost = "proactivePost"
	// NotifyKindTaskFailed 任务失败通知。
	NotifyKindTaskFailed = "taskFailed"
	// NotifyKindQuestion Bot 发起阻塞提问卡片通知。
	NotifyKindQuestion = "question"
	// NotifyKindBlocked Bot 主会话阻塞等待确认通知。
	NotifyKindBlocked = "blocked"
	// NotifyKindSubagentBlocked 编码子代理阻塞通知。
	NotifyKindSubagentBlocked = "subagentBlocked"
	// NotifyKindScheduleFailed 定时任务触发失败通知。
	NotifyKindScheduleFailed = "scheduleFailed"
	// NotifyKindScheduleSessionBlocked 独立定时后台会话阻塞通知。
	NotifyKindScheduleSessionBlocked = "scheduleSessionBlocked"
	// NotifyKindScheduleSessionError 独立定时后台会话报错通知。
	NotifyKindScheduleSessionError = "scheduleSessionError"
)

// BotNotificationKind 客户端通知类型带标签联合体。
type BotNotificationKind struct {
	Kind         string            `json:"kind"`
	Label        *string           `json:"label,omitempty"`
	Summary      *string           `json:"summary,omitempty"`
	Reason       *string           `json:"reason,omitempty"`
	Title        *string           `json:"title,omitempty"`
	Prompt       *BotBlockedPrompt `json:"prompt,omitempty"`
	SubagentName *string           `json:"subagentName,omitempty"`
	Message      *string           `json:"message,omitempty"`
	ScheduleID   *string           `json:"scheduleId,omitempty"`
	ScheduleName *string           `json:"scheduleName,omitempty"`
}

// MarshalJSON 按通知种类编码 BotNotificationKind，仅输出对应分支字段。
func (n BotNotificationKind) MarshalJSON() ([]byte, error) {
	type wire struct {
		Kind         string            `json:"kind"`
		Label        *string           `json:"label,omitempty"`
		Summary      *string           `json:"summary,omitempty"`
		Reason       *string           `json:"reason,omitempty"`
		Title        *string           `json:"title,omitempty"`
		Prompt       *BotBlockedPrompt `json:"prompt,omitempty"`
		SubagentName *string           `json:"subagentName,omitempty"`
		Message      *string           `json:"message,omitempty"`
		ScheduleID   *string           `json:"scheduleId,omitempty"`
		ScheduleName *string           `json:"scheduleName,omitempty"`
	}
	strOrEmpty := func(p *string) *string {
		if p != nil {
			return p
		}
		empty := ""
		return &empty
	}
	switch n.Kind {
	case NotifyKindReply:
		return json.Marshal(wire{Kind: NotifyKindReply, Summary: strOrEmpty(n.Summary)})
	case NotifyKindProactivePost:
		return json.Marshal(wire{Kind: NotifyKindProactivePost, Label: n.Label, Summary: strOrEmpty(n.Summary)})
	case NotifyKindTaskFailed:
		return json.Marshal(wire{Kind: NotifyKindTaskFailed, Reason: strOrEmpty(n.Reason)})
	case NotifyKindQuestion:
		return json.Marshal(wire{Kind: NotifyKindQuestion, Title: strOrEmpty(n.Title)})
	case NotifyKindBlocked:
		return json.Marshal(wire{Kind: NotifyKindBlocked, Prompt: n.Prompt})
	case NotifyKindSubagentBlocked:
		return json.Marshal(wire{Kind: NotifyKindSubagentBlocked, SubagentName: strOrEmpty(n.SubagentName), Message: n.Message})
	case NotifyKindScheduleFailed:
		return json.Marshal(wire{
			Kind:         NotifyKindScheduleFailed,
			ScheduleID:   strOrEmpty(n.ScheduleID),
			ScheduleName: strOrEmpty(n.ScheduleName),
			Reason:       strOrEmpty(n.Reason),
		})
	case NotifyKindScheduleSessionBlocked:
		return json.Marshal(wire{Kind: NotifyKindScheduleSessionBlocked, Prompt: n.Prompt})
	case NotifyKindScheduleSessionError:
		return json.Marshal(wire{Kind: NotifyKindScheduleSessionError, Message: strOrEmpty(n.Message)})
	default:
		return nil, fmt.Errorf("未知的 BotNotificationKind：%q", n.Kind)
	}
}

// UnmarshalJSON 解码 BotNotificationKind。
func (n *BotNotificationKind) UnmarshalJSON(data []byte) error {
	var raw struct {
		Kind         string            `json:"kind"`
		Label        *string           `json:"label"`
		Summary      *string           `json:"summary"`
		Reason       *string           `json:"reason"`
		Title        *string           `json:"title"`
		Prompt       *BotBlockedPrompt `json:"prompt"`
		SubagentName *string           `json:"subagentName"`
		Message      *string           `json:"message"`
		ScheduleID   *string           `json:"scheduleId"`
		ScheduleName *string           `json:"scheduleName"`
	}
	if err := json.Unmarshal(data, &raw); err != nil {
		return err
	}
	switch raw.Kind {
	case NotifyKindReply:
		*n = BotNotificationKind{Kind: NotifyKindReply, Summary: raw.Summary}
	case NotifyKindProactivePost:
		*n = BotNotificationKind{Kind: NotifyKindProactivePost, Label: raw.Label, Summary: raw.Summary}
	case NotifyKindTaskFailed:
		*n = BotNotificationKind{Kind: NotifyKindTaskFailed, Reason: raw.Reason}
	case NotifyKindQuestion:
		*n = BotNotificationKind{Kind: NotifyKindQuestion, Title: raw.Title}
	case NotifyKindBlocked:
		*n = BotNotificationKind{Kind: NotifyKindBlocked, Prompt: raw.Prompt}
	case NotifyKindSubagentBlocked:
		*n = BotNotificationKind{Kind: NotifyKindSubagentBlocked, SubagentName: raw.SubagentName, Message: raw.Message}
	case NotifyKindScheduleFailed:
		*n = BotNotificationKind{
			Kind:         NotifyKindScheduleFailed,
			ScheduleID:   raw.ScheduleID,
			ScheduleName: raw.ScheduleName,
			Reason:       raw.Reason,
		}
	case NotifyKindScheduleSessionBlocked:
		*n = BotNotificationKind{Kind: NotifyKindScheduleSessionBlocked, Prompt: raw.Prompt}
	case NotifyKindScheduleSessionError:
		*n = BotNotificationKind{Kind: NotifyKindScheduleSessionError, Message: raw.Message}
	default:
		return fmt.Errorf("未知的 BotNotificationKind：%q", raw.Kind)
	}
	return nil
}

// 消息片段类型常量。
const (
	// SegmentTypeText 纯文本消息片段。
	SegmentTypeText = "text"
	// SegmentTypeToken 内联 @ 胶囊标签片段。
	SegmentTypeToken = "token"
)

// MessageSegment 消息内容片段带标签联合体。
type MessageSegment struct {
	Type  string       `json:"type"`
	Text  *string      `json:"text,omitempty"`
	Token *InlineToken `json:"token,omitempty"`
}

// MarshalJSON 按片段类型编码 MessageSegment。
func (m MessageSegment) MarshalJSON() ([]byte, error) {
	type wire struct {
		Type  string       `json:"type"`
		Text  *string      `json:"text,omitempty"`
		Token *InlineToken `json:"token,omitempty"`
	}
	if m.Type == SegmentTypeToken && m.Token != nil {
		return json.Marshal(wire{Type: SegmentTypeToken, Token: m.Token})
	}
	text := ""
	if m.Text != nil {
		text = *m.Text
	}
	return json.Marshal(wire{Type: SegmentTypeText, Text: &text})
}

// UnmarshalJSON 解码 MessageSegment，未知类型按空文本降级以兼容存量数据。
func (m *MessageSegment) UnmarshalJSON(data []byte) error {
	var raw struct {
		Type  string       `json:"type"`
		Text  *string      `json:"text"`
		Token *InlineToken `json:"token"`
	}
	if err := json.Unmarshal(data, &raw); err != nil {
		return err
	}
	if raw.Type == SegmentTypeToken {
		if raw.Token == nil {
			return fmt.Errorf("MessageSegment token 缺少 token 字段")
		}
		*m = MessageSegment{Type: SegmentTypeToken, Token: raw.Token}
		return nil
	}
	text := ""
	if raw.Text != nil {
		text = *raw.Text
	}
	*m = MessageSegment{Type: SegmentTypeText, Text: &text}
	return nil
}

// 定时任务触发类型常量。
const (
	// ScheduleKindCron 标准 5 段 Cron 周期触发。
	ScheduleKindCron = "cron"
	// ScheduleKindOnce 指定绝对时间的一次性触发。
	ScheduleKindOnce = "once"
)

// ScheduleKind 定时任务触发方式带标签联合体。
type ScheduleKind struct {
	Type       string     `json:"type"`
	Expression *string    `json:"expression,omitempty"`
	FireAt     *Timestamp `json:"fireAt,omitempty"`
}

// MarshalJSON 按触发类型编码 ScheduleKind。
func (k ScheduleKind) MarshalJSON() ([]byte, error) {
	type wire struct {
		Type       string     `json:"type"`
		Expression *string    `json:"expression,omitempty"`
		FireAt     *Timestamp `json:"fireAt,omitempty"`
	}
	switch k.Type {
	case ScheduleKindCron:
		expr := ""
		if k.Expression != nil {
			expr = *k.Expression
		}
		return json.Marshal(wire{Type: ScheduleKindCron, Expression: &expr})
	case ScheduleKindOnce:
		if k.FireAt == nil {
			return nil, fmt.Errorf("ScheduleKind once 缺少 fireAt 字段")
		}
		return json.Marshal(wire{Type: ScheduleKindOnce, FireAt: k.FireAt})
	default:
		return nil, fmt.Errorf("未知的 ScheduleKind 类型：%q", k.Type)
	}
}

// UnmarshalJSON 解码 ScheduleKind。
func (k *ScheduleKind) UnmarshalJSON(data []byte) error {
	var raw struct {
		Type       string     `json:"type"`
		Expression *string    `json:"expression"`
		FireAt     *Timestamp `json:"fireAt"`
	}
	if err := json.Unmarshal(data, &raw); err != nil {
		return err
	}
	switch raw.Type {
	case ScheduleKindCron:
		if raw.Expression == nil {
			return fmt.Errorf("ScheduleKind cron 缺少 expression 字段")
		}
		*k = ScheduleKind{Type: ScheduleKindCron, Expression: raw.Expression}
	case ScheduleKindOnce:
		if raw.FireAt == nil {
			return fmt.Errorf("ScheduleKind once 缺少 fireAt 字段")
		}
		*k = ScheduleKind{Type: ScheduleKindOnce, FireAt: raw.FireAt}
	default:
		return fmt.Errorf("未知的 ScheduleKind 类型：%q", raw.Type)
	}
	return nil
}

// 定时任务最近一次触发结果类型常量。
const (
	// ScheduleRunTriggered 定时任务触发成功。
	ScheduleRunTriggered = "triggered"
	// ScheduleRunFailed 定时任务触发失败。
	ScheduleRunFailed = "failed"
)

// ScheduleRunStatus 定时任务最近一次运行状态带标签联合体。
type ScheduleRunStatus struct {
	Type    string  `json:"type"`
	Message *string `json:"message,omitempty"`
}

// MarshalJSON 按状态类型编码 ScheduleRunStatus。
func (s ScheduleRunStatus) MarshalJSON() ([]byte, error) {
	type wire struct {
		Type    string  `json:"type"`
		Message *string `json:"message,omitempty"`
	}
	switch s.Type {
	case ScheduleRunTriggered:
		return json.Marshal(wire{Type: ScheduleRunTriggered})
	case ScheduleRunFailed:
		msg := ""
		if s.Message != nil {
			msg = *s.Message
		}
		return json.Marshal(wire{Type: ScheduleRunFailed, Message: &msg})
	default:
		return nil, fmt.Errorf("未知的 ScheduleRunStatus 类型：%q", s.Type)
	}
}

// UnmarshalJSON 解码 ScheduleRunStatus。
func (s *ScheduleRunStatus) UnmarshalJSON(data []byte) error {
	var raw struct {
		Type    string  `json:"type"`
		Message *string `json:"message"`
	}
	if err := json.Unmarshal(data, &raw); err != nil {
		return err
	}
	switch raw.Type {
	case ScheduleRunTriggered:
		*s = ScheduleRunStatus{Type: ScheduleRunTriggered}
	case ScheduleRunFailed:
		if raw.Message == nil {
			return fmt.Errorf("ScheduleRunStatus failed 缺少 message 字段")
		}
		*s = ScheduleRunStatus{Type: ScheduleRunFailed, Message: raw.Message}
	default:
		return fmt.Errorf("未知的 ScheduleRunStatus 类型：%q", raw.Type)
	}
	return nil
}
