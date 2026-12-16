package engine

import (
	"context"
	"encoding/json"
	"math"
	"strings"
	"time"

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

// refreshBotUsage 主动拉取 Agy 等 CLI Agent 的配额用量并合并更新 botUsages。
func (e *Engine) refreshBotUsage(ctx context.Context, botID string) {
	if e.runtime == nil {
		return
	}
	var executable, modelName string
	e.doSync(func() {
		bot, ok := e.findBotLocked(botID)
		if !ok {
			return
		}
		agent, ok := e.findAgentLocked(bot.AgentID)
		if !ok || agent.Integration != protocol.IntegrationAgy {
			return
		}
		executable = agent.ExecutableName()
		modelName = e.botModels[botID]
	})
	if executable == "" {
		return
	}
	parsed := e.runtime.FetchAgyUsage(ctx, executable, modelName)
	if parsed == nil {
		return
	}
	e.doSync(func() {
		bot, ok := e.findBotLocked(botID)
		if !ok {
			return
		}
		agent, ok := e.findAgentLocked(bot.AgentID)
		if !ok || agent.Integration != protocol.IntegrationAgy {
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
