package schedule

import (
	"crypto/md5"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// 定时任务模型、会话派生与触发封包常量。
const (
	// DefaultSessionRotateRuns 独立会话默认跑满多少轮后换新会话（控制上下文膨胀）。
	DefaultSessionRotateRuns = 30
	// ProactiveLabelPrefix 原生定时任务主动推送的标准来源前缀。
	ProactiveLabelPrefix = "定时任务"
	// MaxIDSlugLength 定时任务 ID 中 slug 段最大长度。
	MaxIDSlugLength = 16
	// IDRandomHexLength 定时任务 ID 尾部随机十六进制字符数。
	IDRandomHexLength = 4
	// idRandomByteLength 生成 4 位十六进制随机后缀所需的字节数。
	idRandomByteLength = 2
	// ScheduleIDPrefix 定时任务 ID 固定前缀。
	ScheduleIDPrefix = "sched-"
	// defaultSlugFallback 名称无法提取 ASCII slug 时的默认回退段。
	defaultSlugFallback = "task"
	// ScheduleSessionMarker 独立定时任务后台会话终端名中的标记段（<Bot 终端名>-sched-<8hex>）。
	ScheduleSessionMarker = "-sched-"
	// ScheduleSessionHashBytes 定时任务会话终端名里任务 ID 哈希截取的字节数（4 字节即 8 位十六进制）。
	ScheduleSessionHashBytes = 4
	// ScheduleSessionScope 定时任务后台会话派生 UUID 的作用域标识。
	ScheduleSessionScope = "schedule"
	// EnvelopeTag 定时任务触发消息外层 XML 标签名。
	EnvelopeTag = "lulubot"
	// ShortReminderBody 独立会话复用上下文且指令未变更时的简短提醒正文。
	ShortReminderBody = "按本会话此前收到的指令执行。"
	// DefaultCheckInterval 调度器定期扫描到期任务的默认间隔。
	DefaultCheckInterval = 5 * time.Second
	// IdleReclaimDuration 独立定时任务会话空闲回收时限。
	IdleReclaimDuration = time.Hour
	// targetBotNotFoundMessage 目标 Bot 已被删除时的失败状态文案。
	targetBotNotFoundMessage = "目标 Bot 不存在"
)

// 定时任务参数与状态错误。
var (
	// ErrInvalidSchedule 定时任务参数不合法。
	ErrInvalidSchedule = errors.New("定时任务参数不合法")
	// ErrScheduleNotFound 定时任务不存在。
	ErrScheduleNotFound = errors.New("未找到指定定时任务")
	// ErrBotNotFound 目标 Bot 不存在。
	ErrBotNotFound = errors.New("目标 Bot 不存在")
)

// CreateParams 创建定时任务的入参（cron / delaySeconds / fireAt 三选一）。
type CreateParams struct {
	BotID             string
	Name              string
	Prompt            string
	Cron              *string
	DelaySeconds      *int
	FireAt            *string
	SessionMode       *string
	MaxRuns           *int
	SessionRotateRuns *int
}

// UpdateParams 更新定时任务的入参（仅更新非 nil 字段）。
type UpdateParams struct {
	Name              *string
	Prompt            *string
	Cron              *string
	FireAt            *string
	Enabled           *bool
	MaxRuns           *int
	SessionRotateRuns *int
}

// DefaultSessionMode 按触发类型推导默认会话模式：cron 默认 isolated，once 默认 main。
func DefaultSessionMode(kind protocol.ScheduleKind) string {
	if kind.Type == protocol.ScheduleKindOnce {
		return protocol.ScheduleSessionMain
	}
	return protocol.ScheduleSessionIsolated
}

// MakeID 生成可读的短定时任务 ID：sched-<slug>-<4hex>。
func MakeID(name, randomSuffix string) string {
	slug := makeSlug(name, defaultSlugFallback)
	if len(slug) > MaxIDSlugLength {
		slug = strings.Trim(slug[:MaxIDSlugLength], "-")
	}
	if slug == "" {
		slug = defaultSlugFallback
	}
	suffix := strings.TrimSpace(randomSuffix)
	if suffix == "" {
		var b [idRandomByteLength]byte
		_, _ = rand.Read(b[:])
		suffix = hex.EncodeToString(b[:])
	}
	if len(suffix) > IDRandomHexLength {
		suffix = suffix[:IDRandomHexLength]
	}
	return ScheduleIDPrefix + slug + "-" + suffix
}

func makeSlug(raw, fallback string) string {
	var b strings.Builder
	inDash := false
	for _, r := range strings.ToLower(raw) {
		if (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') {
			b.WriteRune(r)
			inDash = false
		} else if b.Len() > 0 && !inDash {
			b.WriteByte('-')
			inDash = true
		}
	}
	slug := strings.Trim(b.String(), "-")
	if slug == "" {
		return fallback
	}
	return slug
}

// IsDue 判断定时任务在 now 时刻是否处于启用且已到期状态（nextFireAt <= now）。
func IsDue(s protocol.BotSchedule, now time.Time) bool {
	return s.Enabled && s.NextFireAt != nil && !s.NextFireAt.Time.After(now)
}

// AdvanceOnFire 定时触发前推进任务状态：记录触发时间、递增次数、重算下次触发时间；一次性或达到 maxRuns 后自动暂停。
func AdvanceOnFire(s *protocol.BotSchedule, now time.Time, loc *time.Location) {
	ts := protocol.NewTimestamp(now)
	s.LastFiredAt = &ts
	s.FireCount++
	s.LastStatus = &protocol.ScheduleRunStatus{Type: protocol.ScheduleRunTriggered}

	if s.MaxRuns != nil && s.FireCount >= *s.MaxRuns {
		s.Enabled = false
		s.NextFireAt = nil
		return
	}

	switch s.Kind.Type {
	case protocol.ScheduleKindOnce:
		s.Enabled = false
		s.NextFireAt = nil
	case protocol.ScheduleKindCron:
		if s.Kind.Expression != nil {
			if parsed, err := ParseCron(*s.Kind.Expression); err == nil {
				if next, ok := parsed.NextFireTime(now, loc); ok {
					nextTS := protocol.NewTimestamp(next)
					s.NextFireAt = &nextTS
					return
				}
			}
		}
		s.Enabled = false
		s.NextFireAt = nil
	default:
		s.Enabled = false
		s.NextFireAt = nil
	}
}

// RecordManualRun 手动立即执行时仅更新最近触发时间、次数与状态，不影响原有定时周期。
func RecordManualRun(s *protocol.BotSchedule, now time.Time) {
	ts := protocol.NewTimestamp(now)
	s.LastFiredAt = &ts
	s.FireCount++
	s.LastStatus = &protocol.ScheduleRunStatus{Type: protocol.ScheduleRunTriggered}
}

// EffectiveSessionRotateRuns 返回实际生效的独立会话换代轮数（未设置时使用默认值）。
func EffectiveSessionRotateRuns(s protocol.BotSchedule) int {
	if s.SessionRotateRuns != nil && *s.SessionRotateRuns > 0 {
		return *s.SessionRotateRuns
	}
	return DefaultSessionRotateRuns
}

// BeginSessionRound 投递前登记独立会话一轮：跑满换代轮数时递增代数并归零计数（返回 true），再计入本轮；主会话任务不计轮次。
func BeginSessionRound(s *protocol.BotSchedule) bool {
	if s.SessionMode != protocol.ScheduleSessionIsolated {
		return false
	}
	rotated := s.SessionRuns >= EffectiveSessionRotateRuns(*s)
	if rotated {
		s.SessionEpoch++
		s.SessionRuns = 0
	}
	s.SessionRuns++
	return rotated
}

// SkipOverlappedTick 上一轮尚未结束时跳过本次重叠 Cron 周期：仅顺延下次触发时间，不累加执行次数。
func SkipOverlappedTick(s *protocol.BotSchedule, now time.Time, loc *time.Location) {
	if !s.Enabled || s.Kind.Type != protocol.ScheduleKindCron || s.Kind.Expression == nil {
		return
	}
	parsed, err := ParseCron(*s.Kind.Expression)
	if err != nil {
		return
	}
	if next, ok := parsed.NextFireTime(now, loc); ok {
		nextTS := protocol.NewTimestamp(next)
		s.NextFireAt = &nextTS
	}
}

// NeedsFullPrompt 判断本轮是否需要下发完整指令：主会话任务每次都发；独立会话只在每代首轮或指令变更重置后发。
func NeedsFullPrompt(s protocol.BotSchedule) bool {
	return s.SessionMode == protocol.ScheduleSessionMain || s.SessionRuns <= 1
}

// ShouldSendFullPrompt 综合会话轮次与目标会话是否存在可恢复对话，决定是否发送完整指令。
func ShouldSendFullPrompt(s protocol.BotSchedule, hasConversation bool) bool {
	return NeedsFullPrompt(s) || !hasConversation
}

// FormatTriggerMessage 生成投递给 Bot 会话的定时任务触发封包：<lulubot schedule="..." name="...">。
func FormatTriggerMessage(s protocol.BotSchedule, includePrompt bool) string {
	body := ShortReminderBody
	if includePrompt {
		body = strings.TrimSpace(s.Prompt)
	}
	escapedBody := strings.ReplaceAll(body, "</"+EnvelopeTag, "&lt;/"+EnvelopeTag)
	attrs := fmt.Sprintf(` schedule="%s" name="%s"`, escapeXMLAttr(s.ID), escapeXMLAttr(s.Name))
	if escapedBody == "" {
		return "<" + EnvelopeTag + attrs + "/>"
	}
	return "<" + EnvelopeTag + attrs + ">\n" + escapedBody + "\n</" + EnvelopeTag + ">"
}

func escapeXMLAttr(v string) string {
	return strings.NewReplacer(
		"&", "&amp;",
		"<", "&lt;",
		`"`, "&quot;",
		"\n", " ",
	).Replace(v)
}

// SessionName 生成独立定时任务后台会话终端名：<Bot 终端名>-sched-<任务 ID 的 4 字节 MD5 十六进制>。
func SessionName(baseSessionName, scheduleID string) string {
	sum := md5.Sum([]byte(scheduleID))
	return fmt.Sprintf("%s%s%x", baseSessionName, ScheduleSessionMarker, sum[:ScheduleSessionHashBytes])
}

// IsScheduleSessionName 判断终端名是否属于指定 Bot 的独立定时任务后台会话。
func IsScheduleSessionName(name, baseSessionName string) bool {
	return strings.HasPrefix(name, baseSessionName+ScheduleSessionMarker)
}

// DerivedSessionID 基于 botID、scheduleID 与会话代数派生确定性 RFC 4122 v3（MD5）小写 UUID。
func DerivedSessionID(botID, scheduleID string, sessionEpoch int) string {
	scope := fmt.Sprintf("%s/%s/%d", ScheduleSessionScope, scheduleID, sessionEpoch)
	sum := md5.Sum([]byte(botID + "/" + scope))
	sum[6] = (sum[6] & 0x0f) | 0x30
	sum[8] = (sum[8] & 0x3f) | 0x80
	return fmt.Sprintf("%x-%x-%x-%x-%x", sum[0:4], sum[4:6], sum[6:8], sum[8:10], sum[10:16])
}

// ScheduleSession 派生独立定时任务专用的后台会话 Bot 副本（会话 ID 随 sessionEpoch 轮换）。
func ScheduleSession(bot protocol.Bot, s protocol.BotSchedule, hasConversation bool) protocol.Bot {
	session := bot
	if bot.ScheduleAgentID != nil && *bot.ScheduleAgentID != "" {
		session.AgentID = *bot.ScheduleAgentID
	}
	session.HerdrSessionName = SessionName(bot.HerdrSessionName, s.ID)
	derived := DerivedSessionID(bot.ID, s.ID, s.SessionEpoch)
	session.SessionID = &derived
	session.HasConversation = hasConversation
	return session
}

// HasActiveScheduleStatus 判断独立定时会话当前运行态是否处于活跃执行、阻塞或报错态。
func HasActiveScheduleStatus(status protocol.BotRuntimeStatus) bool {
	switch status.State {
	case protocol.BotStateWorking, protocol.BotStateRunning, protocol.BotStateBlocked:
		return true
	case protocol.BotStateIdle:
		return NormalizedErrorMessage(&status) != ""
	default:
		return false
	}
}

// ParseISO8601Date 解析 RFC3339 或不带时区偏移的本地 ISO-8601 时间字符串。
func ParseISO8601Date(raw string, loc *time.Location) (time.Time, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return time.Time{}, fmt.Errorf("%w: 时间字符串不能为空", ErrInvalidSchedule)
	}
	if t, err := time.Parse(time.RFC3339Nano, trimmed); err == nil {
		return t, nil
	}
	if t, err := time.Parse(time.RFC3339, trimmed); err == nil {
		return t, nil
	}
	if loc == nil {
		loc = time.Local
	}
	localLayouts := []string{
		"2006-01-02T15:04:05",
		"2006-01-02 15:04:05",
		"2006-01-02T15:04",
		"2006-01-02 15:04",
	}
	for _, layout := range localLayouts {
		if t, err := time.ParseInLocation(layout, trimmed, loc); err == nil {
			return t, nil
		}
	}
	return time.Time{}, fmt.Errorf("%w: fire_at 格式无效，请使用 ISO-8601 格式", ErrInvalidSchedule)
}

// BuildNewSchedule 校验创建参数并构造新的 BotSchedule。
func BuildNewSchedule(params CreateParams, now time.Time, loc *time.Location) (protocol.BotSchedule, error) {
	name := strings.TrimSpace(params.Name)
	if name == "" {
		return protocol.BotSchedule{}, fmt.Errorf("%w: name 不能为空", ErrInvalidSchedule)
	}
	prompt := strings.TrimSpace(params.Prompt)
	if prompt == "" {
		return protocol.BotSchedule{}, fmt.Errorf("%w: prompt 不能为空", ErrInvalidSchedule)
	}
	if params.MaxRuns != nil && *params.MaxRuns < 1 {
		return protocol.BotSchedule{}, fmt.Errorf("%w: max_runs 必须是大于 0 的整数", ErrInvalidSchedule)
	}
	if params.SessionRotateRuns != nil && *params.SessionRotateRuns < 1 {
		return protocol.BotSchedule{}, fmt.Errorf("%w: session_rotate_runs 必须是大于 0 的整数", ErrInvalidSchedule)
	}

	var mode string
	if params.SessionMode != nil && strings.TrimSpace(*params.SessionMode) != "" {
		switch strings.ToLower(strings.TrimSpace(*params.SessionMode)) {
		case protocol.ScheduleSessionIsolated:
			mode = protocol.ScheduleSessionIsolated
		case protocol.ScheduleSessionMain:
			mode = protocol.ScheduleSessionMain
		default:
			return protocol.BotSchedule{}, fmt.Errorf("%w: session_mode 无效，请传入 isolated 或 main", ErrInvalidSchedule)
		}
	}

	cronStr := trimmedOrEmpty(params.Cron)
	fireAtStr := trimmedOrEmpty(params.FireAt)
	specified := 0
	if cronStr != "" {
		specified++
	}
	if params.DelaySeconds != nil {
		specified++
	}
	if fireAtStr != "" {
		specified++
	}
	if specified != 1 {
		return protocol.BotSchedule{}, fmt.Errorf("%w: cron、delay_seconds、fire_at 必须且只能指定其中一项", ErrInvalidSchedule)
	}

	var kind protocol.ScheduleKind
	var nextFire time.Time
	switch {
	case cronStr != "":
		parsed, err := ParseCron(cronStr)
		if err != nil {
			return protocol.BotSchedule{}, fmt.Errorf("%w: %v", ErrInvalidSchedule, err)
		}
		next, ok := parsed.NextFireTime(now, loc)
		if !ok {
			return protocol.BotSchedule{}, fmt.Errorf("%w: Cron 表达式「%s」在可预期时间内没有未来触发时间", ErrInvalidSchedule, cronStr)
		}
		expr := parsed.RawValue
		kind = protocol.ScheduleKind{Type: protocol.ScheduleKindCron, Expression: &expr}
		nextFire = next
	case params.DelaySeconds != nil:
		if *params.DelaySeconds <= 0 {
			return protocol.BotSchedule{}, fmt.Errorf("%w: delay_seconds 必须是大于 0 的整数", ErrInvalidSchedule)
		}
		target := now.Add(time.Duration(*params.DelaySeconds) * time.Second)
		ts := protocol.NewTimestamp(target)
		kind = protocol.ScheduleKind{Type: protocol.ScheduleKindOnce, FireAt: &ts}
		nextFire = target
	default:
		target, err := ParseISO8601Date(fireAtStr, loc)
		if err != nil {
			return protocol.BotSchedule{}, err
		}
		if !target.After(now) {
			return protocol.BotSchedule{}, fmt.Errorf("%w: fire_at 必须是晚于当前时间的未来时间", ErrInvalidSchedule)
		}
		ts := protocol.NewTimestamp(target)
		kind = protocol.ScheduleKind{Type: protocol.ScheduleKindOnce, FireAt: &ts}
		nextFire = target
	}

	if mode == "" {
		mode = DefaultSessionMode(kind)
	}
	nextTS := protocol.NewTimestamp(nextFire)
	return protocol.BotSchedule{
		ID:                MakeID(name, ""),
		BotID:             params.BotID,
		Name:              name,
		Kind:              kind,
		Prompt:            prompt,
		SessionMode:       mode,
		Enabled:           true,
		CreatedAt:         protocol.NewTimestamp(now),
		NextFireAt:        &nextTS,
		MaxRuns:           params.MaxRuns,
		SessionRotateRuns: params.SessionRotateRuns,
	}, nil
}

// ApplyUpdate 校验并把更新字段应用到已有定时任务；若名称或指令变更，自动重置 SessionRuns=0 以便下一轮下发完整指令。
func ApplyUpdate(existing protocol.BotSchedule, params UpdateParams, now time.Time, loc *time.Location) (protocol.BotSchedule, error) {
	cronStr := trimmedOrEmpty(params.Cron)
	fireAtStr := trimmedOrEmpty(params.FireAt)
	if cronStr != "" && fireAtStr != "" {
		return protocol.BotSchedule{}, fmt.Errorf("%w: cron 与 fire_at 不能同时指定", ErrInvalidSchedule)
	}
	if params.MaxRuns != nil && *params.MaxRuns < 1 {
		return protocol.BotSchedule{}, fmt.Errorf("%w: max_runs 必须是大于 0 的整数", ErrInvalidSchedule)
	}
	if params.SessionRotateRuns != nil && *params.SessionRotateRuns < 1 {
		return protocol.BotSchedule{}, fmt.Errorf("%w: session_rotate_runs 必须是大于 0 的整数", ErrInvalidSchedule)
	}

	updated := existing
	ruleChanged := false
	switch {
	case cronStr != "":
		parsed, err := ParseCron(cronStr)
		if err != nil {
			return protocol.BotSchedule{}, fmt.Errorf("%w: %v", ErrInvalidSchedule, err)
		}
		expr := parsed.RawValue
		updated.Kind = protocol.ScheduleKind{Type: protocol.ScheduleKindCron, Expression: &expr}
		ruleChanged = true
	case fireAtStr != "":
		target, err := ParseISO8601Date(fireAtStr, loc)
		if err != nil {
			return protocol.BotSchedule{}, err
		}
		if !target.After(now) {
			return protocol.BotSchedule{}, fmt.Errorf("%w: fire_at 必须是晚于当前时间的未来时间", ErrInvalidSchedule)
		}
		ts := protocol.NewTimestamp(target)
		updated.Kind = protocol.ScheduleKind{Type: protocol.ScheduleKindOnce, FireAt: &ts}
		ruleChanged = true
	}

	if params.Name != nil {
		trimmed := strings.TrimSpace(*params.Name)
		if trimmed == "" {
			return protocol.BotSchedule{}, fmt.Errorf("%w: name 不能为空", ErrInvalidSchedule)
		}
		updated.Name = trimmed
	}
	if params.Prompt != nil {
		trimmed := strings.TrimSpace(*params.Prompt)
		if trimmed == "" {
			return protocol.BotSchedule{}, fmt.Errorf("%w: prompt 不能为空", ErrInvalidSchedule)
		}
		updated.Prompt = trimmed
	}

	targetEnabled := existing.Enabled
	if params.Enabled != nil {
		targetEnabled = *params.Enabled
	}
	reEnabling := targetEnabled && (!existing.Enabled || existing.NextFireAt == nil)
	if !targetEnabled {
		updated.NextFireAt = nil
	} else if ruleChanged || reEnabling {
		nextTS, err := computeNextFireTimestamp(updated.Kind, now, loc)
		if err != nil {
			return protocol.BotSchedule{}, err
		}
		updated.NextFireAt = &nextTS
	}
	updated.Enabled = targetEnabled

	if params.MaxRuns != nil {
		v := *params.MaxRuns
		updated.MaxRuns = &v
	}
	if params.SessionRotateRuns != nil {
		v := *params.SessionRotateRuns
		updated.SessionRotateRuns = &v
	}
	// 名称或指令发生变更时重置本代会话轮数，下一轮触发将重新下发完整指令
	if updated.Name != existing.Name || updated.Prompt != existing.Prompt {
		updated.SessionRuns = 0
	}
	return updated, nil
}

func computeNextFireTimestamp(kind protocol.ScheduleKind, now time.Time, loc *time.Location) (protocol.Timestamp, error) {
	switch kind.Type {
	case protocol.ScheduleKindCron:
		if kind.Expression == nil {
			return protocol.Timestamp{}, fmt.Errorf("%w: Cron 表达式无效", ErrInvalidSchedule)
		}
		parsed, err := ParseCron(*kind.Expression)
		if err != nil {
			return protocol.Timestamp{}, fmt.Errorf("%w: %v", ErrInvalidSchedule, err)
		}
		next, ok := parsed.NextFireTime(now, loc)
		if !ok {
			return protocol.Timestamp{}, fmt.Errorf("%w: Cron 表达式「%s」无法计算未来触发时间", ErrInvalidSchedule, *kind.Expression)
		}
		return protocol.NewTimestamp(next), nil
	case protocol.ScheduleKindOnce:
		if kind.FireAt == nil || !kind.FireAt.Time.After(now) {
			return protocol.Timestamp{}, fmt.Errorf("%w: 一次性任务的触发时间已过，请同时传入新的 fire_at 或改用 cron", ErrInvalidSchedule)
		}
		return *kind.FireAt, nil
	default:
		return protocol.Timestamp{}, fmt.Errorf("%w: 未知的任务触发类型 %q", ErrInvalidSchedule, kind.Type)
	}
}

func trimmedOrEmpty(p *string) string {
	if p == nil {
		return ""
	}
	return strings.TrimSpace(*p)
}
