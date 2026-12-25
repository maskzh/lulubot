package engine

import (
	"context"
	"encoding/json"
	"math"
	"strings"
	"time"

	"github.com/maskzh/lulubot/server/internal/adapter"
	"github.com/maskzh/lulubot/server/internal/protocol"
)

// 用量百分比约束常量。
const (
	// minUsagePercent 用量百分比下限。
	minUsagePercent = 0
	// maxUsagePercent 用量百分比上限。
	maxUsagePercent = 100
)

// handleStatusLine 解析 Claude Code statusLine 用量上报并合并更新 botUsages。
func (e *Engine) handleStatusLine(botID, sessionKey string, payload []byte) {
	if strings.TrimSpace(botID) == "" {
		return
	}
	parsed := parseClaudeStatusLineUsage(payload, e.clock().UTC())
	if parsed == nil {
		return
	}
	e.doSync(func() {
		bot, ok := e.findBotLocked(botID)
		if !ok {
			return
		}
		explicitKey := strings.TrimSpace(sessionKey)
		key := explicitKey
		if key == "" {
			key = bot.HerdrSessionName
		}
		if key != "" && key != bot.HerdrSessionName {
			return
		}
		agent, ok := e.findAgentLocked(bot.AgentID)
		if !ok || agent.Integration != protocol.IntegrationClaudeCode {
			return
		}
		existing, hasExisting := e.botUsages[botID]
		merged := mergeBotUsage(existing, hasExisting, *parsed)
		if hasExisting && hasSameUsagePercentages(merged, existing) {
			return
		}
		e.botUsages[botID] = merged
		e.broadcastLocked(protocol.EventBotUsages, protocol.BotUsagesEventData{BotUsages: copyMap(e.botUsages)})
	})
}

// refreshBotUsage 主动查询当前 Agent 配额，切换后丢弃旧请求的返回值。
func (e *Engine) refreshBotUsage(ctx context.Context, botID string) {
	var agent protocol.ExternalAgent
	var modelName string
	e.doSync(func() {
		if bot, ok := e.findBotLocked(botID); ok {
			agent, _ = e.findAgentLocked(bot.AgentID)
			modelName = e.botModels[botID]
		}
	})
	executable := agent.ExecutableName()
	if executable == "" {
		return
	}
	var parsed *protocol.BotUsage
	switch agent.Integration {
	case protocol.IntegrationAgy:
		if e.runtime != nil {
			parsed = e.runtime.FetchAgyUsage(ctx, executable, modelName)
		}
	case protocol.IntegrationCodex:
		run := e.modelStdioRunner
		if run == nil && e.loginShell != nil {
			run = e.loginShell.RunStdio
		}
		if run == nil {
			return
		}
		// 限制设置页等待 Codex 的最长时间。
		const usageTimeout = 10 * time.Second
		ctx, cancel := context.WithTimeout(ctx, usageTimeout)
		defer cancel()
		data, err := adapter.ReadCodexRateLimits(ctx, executable, run)
		if err != nil {
			return
		}
		parsed = parseCodexUsage(data, e.clock().UTC())
	}
	if parsed == nil {
		return
	}
	e.doSync(func() {
		bot, ok := e.findBotLocked(botID)
		if !ok || bot.AgentID != agent.ID {
			return
		}
		existing, hasExisting := e.botUsages[botID]
		merged := mergeBotUsage(existing, hasExisting, *parsed)
		if hasExisting && hasSameUsagePercentages(merged, existing) {
			return
		}
		e.botUsages[botID] = merged
		e.broadcastLocked(protocol.EventBotUsages, protocol.BotUsagesEventData{BotUsages: copyMap(e.botUsages)})
	})
}

// --- Claude statusLine 用量解析与合并 ---

func parseClaudeStatusLineUsage(data []byte, now time.Time) *protocol.BotUsage {
	var raw struct {
		ContextWindow *struct {
			UsedPercentage *float64 `json:"used_percentage"`
		} `json:"context_window"`
		RateLimits *struct {
			FiveHour *claudeRateWindow `json:"five_hour"`
			SevenDay *claudeRateWindow `json:"seven_day"`
		} `json:"rate_limits"`
	}
	if err := json.Unmarshal(data, &raw); err != nil {
		return nil
	}
	var ctxPct, fivePct, sevenPct *int
	var fiveReset, sevenReset *protocol.Timestamp
	if raw.ContextWindow != nil && raw.ContextWindow.UsedPercentage != nil {
		v := clampUsagePercent(*raw.ContextWindow.UsedPercentage)
		ctxPct = &v
	}
	if raw.RateLimits != nil {
		if raw.RateLimits.FiveHour != nil {
			if raw.RateLimits.FiveHour.UsedPercentage != nil {
				v := clampUsagePercent(*raw.RateLimits.FiveHour.UsedPercentage)
				fivePct = &v
			}
			fiveReset = parseFlexibleTimestamp(raw.RateLimits.FiveHour.ResetsAt)
		}
		if raw.RateLimits.SevenDay != nil {
			if raw.RateLimits.SevenDay.UsedPercentage != nil {
				v := clampUsagePercent(*raw.RateLimits.SevenDay.UsedPercentage)
				sevenPct = &v
			}
			sevenReset = parseFlexibleTimestamp(raw.RateLimits.SevenDay.ResetsAt)
		}
	}
	if ctxPct == nil && fivePct == nil && sevenPct == nil {
		return nil
	}
	ts := protocol.NewTimestamp(now)
	return &protocol.BotUsage{
		ContextUsedPercent:  ctxPct,
		FiveHourUsedPercent: fivePct,
		SevenDayUsedPercent: sevenPct,
		FiveHourResetsAt:    fiveReset,
		SevenDayResetsAt:    sevenReset,
		UpdatedAt:           &ts,
	}
}

type claudeRateWindow struct {
	UsedPercentage *float64        `json:"used_percentage"`
	ResetsAt       json.RawMessage `json:"resets_at"`
}

func parseFlexibleTimestamp(raw json.RawMessage) *protocol.Timestamp {
	trimmed := strings.TrimSpace(string(raw))
	if trimmed == "" || trimmed == "null" {
		return nil
	}
	var secs float64
	if err := json.Unmarshal(raw, &secs); err == nil && !math.IsNaN(secs) && !math.IsInf(secs, 0) {
		ts := protocol.NewTimestamp(protocol.UnixSecondsToTime(secs))
		return &ts
	}
	var str string
	if err := json.Unmarshal(raw, &str); err == nil && strings.TrimSpace(str) != "" {
		if ts, err := protocol.ParseTimestamp(strings.TrimSpace(str)); err == nil {
			return &ts
		}
	}
	return nil
}

func clampUsagePercent(v float64) int {
	if math.IsNaN(v) || math.IsInf(v, 0) {
		return minUsagePercent
	}
	n := int(math.Round(v))
	if n < minUsagePercent {
		return minUsagePercent
	}
	if n > maxUsagePercent {
		return maxUsagePercent
	}
	return n
}

func mergeBotUsage(existing protocol.BotUsage, hasExisting bool, newer protocol.BotUsage) protocol.BotUsage {
	if !hasExisting {
		return newer
	}
	out := existing
	if newer.ContextUsedPercent != nil {
		out.ContextUsedPercent = newer.ContextUsedPercent
	}
	if newer.FiveHourUsedPercent != nil {
		out.FiveHourUsedPercent = newer.FiveHourUsedPercent
		out.FiveHourResetsAt = newer.FiveHourResetsAt
	} else if newer.FiveHourResetsAt != nil {
		out.FiveHourResetsAt = newer.FiveHourResetsAt
	}
	if newer.SevenDayUsedPercent != nil {
		out.SevenDayUsedPercent = newer.SevenDayUsedPercent
		out.SevenDayResetsAt = newer.SevenDayResetsAt
	} else if newer.SevenDayResetsAt != nil {
		out.SevenDayResetsAt = newer.SevenDayResetsAt
	}
	if newer.UpdatedAt != nil {
		out.UpdatedAt = newer.UpdatedAt
	}
	return out
}

func hasSameUsagePercentages(a, b protocol.BotUsage) bool {
	return equalIntPtr(a.ContextUsedPercent, b.ContextUsedPercent) &&
		equalIntPtr(a.FiveHourUsedPercent, b.FiveHourUsedPercent) &&
		equalIntPtr(a.SevenDayUsedPercent, b.SevenDayUsedPercent) &&
		sameTimestampPtr(a.FiveHourResetsAt, b.FiveHourResetsAt) &&
		sameTimestampPtr(a.SevenDayResetsAt, b.SevenDayResetsAt)
}

func equalIntPtr(a, b *int) bool {
	if a == nil && b == nil {
		return true
	}
	if a == nil || b == nil {
		return false
	}
	return *a == *b
}

// parseCodexUsage 按实际窗口时长匹配，避免把单独的周配额显示成 5 小时用量。
func parseCodexUsage(data []byte, now time.Time) *protocol.BotUsage {
	type window struct {
		Used    *float64        `json:"usedPercent"`
		Minutes int             `json:"windowDurationMins"`
		Reset   json.RawMessage `json:"resetsAt"`
	}
	type limits struct {
		Primary   *window `json:"primary"`
		Secondary *window `json:"secondary"`
	}
	var response struct {
		Limits limits            `json:"rateLimits"`
		ByID   map[string]limits `json:"rateLimitsByLimitId"`
	}
	if json.Unmarshal(data, &response) != nil {
		return nil
	}
	quota := response.Limits
	if codex, ok := response.ByID["codex"]; ok {
		quota = codex
	}
	ts := protocol.NewTimestamp(now)
	usage := protocol.BotUsage{UpdatedAt: &ts}
	for _, w := range []*window{quota.Primary, quota.Secondary} {
		if w == nil || w.Used == nil {
			continue
		}
		percent := clampUsagePercent(*w.Used)
		switch w.Minutes {
		case 5 * 60:
			usage.FiveHourUsedPercent = &percent
			usage.FiveHourResetsAt = parseFlexibleTimestamp(w.Reset)
		case 7 * 24 * 60:
			usage.SevenDayUsedPercent = &percent
			usage.SevenDayResetsAt = parseFlexibleTimestamp(w.Reset)
		}
	}
	if usage.FiveHourUsedPercent == nil && usage.SevenDayUsedPercent == nil {
		return nil
	}
	return &usage
}
