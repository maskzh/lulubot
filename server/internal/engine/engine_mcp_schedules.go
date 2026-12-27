package engine

import (
	"context"
	"fmt"
	"strings"
	"time"

	"github.com/maskzh/lulubot/server/internal/mcp"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/schedule"
)

// MCP 定时任务工具常量。
const (
	// scheduleDisplayTimeLayout 定时任务文本展示使用的本地时间格式。
	scheduleDisplayTimeLayout = "2006-01-02 15:04:05 -07:00"
)

// --- 定时任务 MCP 工具（schedule_create / schedule_list / schedule_update / schedule_delete） ---

// validateScheduleDeliveryThread 校验投递目标话题：非空时必须为当前 Bot 下的开放非后台话题且项目活跃。
func (b *engineMCPBackend) validateScheduleDeliveryThread(botID, threadID string) error {
	target := strings.TrimSpace(threadID)
	if target == "" {
		return nil
	}
	var verr error
	if !b.eng.doSync(func() {
		th, _, ok := b.eng.findThreadLocked(target)
		switch {
		case !ok:
			verr = mcp.ToolError{Message: fmt.Sprintf("投递目标话题「%s」不存在", target)}
		case th.BotID != botID:
			verr = mcp.ToolError{Message: fmt.Sprintf("投递目标话题「%s」不属于当前 Bot", target)}
		case !th.IsOpen():
			verr = mcp.ToolError{Message: fmt.Sprintf("投递目标话题「%s」已关闭", target)}
		case th.IsSystemBackground():
			verr = mcp.ToolError{Message: fmt.Sprintf("投递目标话题「%s」是系统后台话题，不能作为投递目标", target)}
		case !b.eng.projectThreadActiveLocked(th):
			verr = mcp.ToolError{Message: fmt.Sprintf("投递目标话题「%s」所属项目已归档", target)}
		}
	}) {
		return mcp.ToolError{Message: "引擎正在停止"}
	}
	return verr
}

func (b *engineMCPBackend) ScheduleCreate(_ context.Context, caller mcp.Caller, params mcp.ScheduleCreateParams) (string, error) {
	if err := b.validateCaller(caller); err != nil {
		return "", err
	}
	if err := b.validateScheduleDeliveryThread(caller.Bot.ID, params.DeliveryThreadID); err != nil {
		return "", err
	}
	item, err := schedule.BuildNewSchedule(schedule.CreateParams{
		BotID:             caller.Bot.ID,
		Name:              params.Name,
		Prompt:            params.Prompt,
		Cron:              params.Cron,
		DelaySeconds:      params.DelaySeconds,
		FireAt:            params.FireAt,
		SessionMode:       params.SessionMode,
		MaxRuns:           params.MaxRuns,
		SessionRotateRuns: params.SessionRotateRuns,
		DeliveryThreadID:  params.DeliveryThreadID,
	}, b.eng.clock(), time.Local)
	if err != nil {
		return "", mcp.ToolError{Message: err.Error()}
	}
	var createErr error
	b.eng.doSync(func() {
		bot, ok := b.eng.findBotLocked(caller.Bot.ID)
		if !ok {
			createErr = fmt.Errorf("Bot 不存在")
			return
		}
		if item.SessionMode == protocol.ScheduleSessionIsolated {
			th, err := b.eng.createScheduleThreadRecordLocked(item, bot, "")
			if err != nil {
				createErr = err
				return
			}
			item.ThreadID = th.ID
		} else {
			item.ThreadID = bot.ID
		}
		if err := b.eng.store.UpsertSchedule(item); err != nil {
			createErr = err
			return
		}
		b.eng.reloadSchedulesLocked(true, false)
		b.eng.reloadLocked(true)
		b.eng.completeRepliedTasksLocked()
	})
	if createErr != nil {
		return "", createErr
	}
	return "已创建定时任务：\n" + formatScheduleDetail(item, false), nil
}

func (b *engineMCPBackend) ScheduleList(_ context.Context, caller mcp.Caller, params mcp.ScheduleListParams) (string, error) {
	items := b.eng.store.LoadSchedules()
	if params.ID != nil && strings.TrimSpace(*params.ID) != "" {
		targetID := strings.TrimSpace(*params.ID)
		for _, sc := range items {
			if sc.ID != targetID {
				continue
			}
			if sc.BotID != caller.Bot.ID {
				return "", mcp.ToolError{Message: fmt.Sprintf("定时任务「%s」不属于当前 Bot，无权查看", targetID)}
			}
			return formatScheduleDetail(sc, true), nil
		}
		return "", mcp.ToolError{Message: fmt.Sprintf("未找到定时任务「%s」，请先用 schedule_list 查看", targetID)}
	}
	var owned []protocol.BotSchedule
	for _, sc := range items {
		if sc.BotID == caller.Bot.ID && (params.IncludeDisabled || sc.Enabled) {
			owned = append(owned, sc)
		}
	}
	if len(owned) == 0 {
		if params.IncludeDisabled {
			return fmt.Sprintf("当前「%s」还没有定时任务。", caller.Bot.Name), nil
		}
		return fmt.Sprintf("当前「%s」没有已启用的定时任务。", caller.Bot.Name), nil
	}
	lines := make([]string, len(owned))
	for i, sc := range owned {
		lines[i] = formatScheduleSummary(sc, params.IncludePrompt)
	}
	return strings.Join(lines, "\n"), nil
}

func (b *engineMCPBackend) ScheduleUpdate(_ context.Context, caller mcp.Caller, params mcp.ScheduleUpdateParams) (string, error) {
	if err := b.validateCaller(caller); err != nil {
		return "", err
	}
	targetID := strings.TrimSpace(params.ID)
	if targetID == "" {
		return "", mcp.ToolError{Message: "id 不能为空"}
	}
	if params.DeliveryThreadID != nil {
		if err := b.validateScheduleDeliveryThread(caller.Bot.ID, *params.DeliveryThreadID); err != nil {
			return "", err
		}
	}
	apply := func(existing protocol.BotSchedule) (protocol.BotSchedule, error) {
		if existing.BotID != caller.Bot.ID {
			return protocol.BotSchedule{}, mcp.ToolError{Message: fmt.Sprintf("定时任务「%s」不属于当前 Bot，无权修改", targetID)}
		}
		updated, err := schedule.ApplyUpdate(existing, schedule.UpdateParams{
			Name:              params.Name,
			Prompt:            params.Prompt,
			Cron:              params.Cron,
			FireAt:            params.FireAt,
			Enabled:           params.Enabled,
			MaxRuns:           params.MaxRuns,
			SessionRotateRuns: params.SessionRotateRuns,
			DeliveryThreadID:  params.DeliveryThreadID,
		}, b.eng.clock(), time.Local)
		if err != nil {
			return protocol.BotSchedule{}, mcp.ToolError{Message: err.Error()}
		}
		return updated, nil
	}
	if b.eng.scheduler != nil {
		updated, err := b.eng.scheduler.Update(targetID, apply)
		if err != nil {
			if err == schedule.ErrScheduleNotFound {
				return "", mcp.ToolError{Message: fmt.Sprintf("未找到定时任务「%s」，请先用 schedule_list 查看", targetID)}
			}
			return "", err
		}
		b.syncScheduleThreadTitle(updated)
		return "已更新定时任务：\n" + formatScheduleDetail(updated, false), nil
	}
	var existing *protocol.BotSchedule
	for _, sc := range b.eng.store.LoadSchedules() {
		if sc.ID == targetID {
			cp := sc
			existing = &cp
			break
		}
	}
	if existing == nil {
		return "", mcp.ToolError{Message: fmt.Sprintf("未找到定时任务「%s」，请先用 schedule_list 查看", targetID)}
	}
	updated, err := apply(*existing)
	if err != nil {
		return "", err
	}
	if err := b.eng.store.UpsertSchedule(updated); err != nil {
		return "", err
	}
	b.syncScheduleThreadTitle(updated)
	b.notifyStoreChanged()
	return "已更新定时任务：\n" + formatScheduleDetail(updated, false), nil
}

// syncScheduleThreadTitle 同步定时任务话题标题与任务名称一致。
func (b *engineMCPBackend) syncScheduleThreadTitle(sc protocol.BotSchedule) {
	if sc.ThreadID == "" || strings.TrimSpace(sc.Name) == "" {
		return
	}
	b.eng.doSync(func() {
		_, _, _ = b.eng.mutateThreadLocked(sc.ThreadID, func(cur *protocol.Thread) bool {
			if cur.Title == sc.Name {
				return false
			}
			cur.Title = sc.Name
			return true
		})
	})
}

func (b *engineMCPBackend) ScheduleDelete(_ context.Context, caller mcp.Caller, id string) (string, error) {
	if err := b.validateCaller(caller); err != nil {
		return "", err
	}
	targetID := strings.TrimSpace(id)
	if targetID == "" {
		return "", mcp.ToolError{Message: "id 不能为空"}
	}
	var existing *protocol.BotSchedule
	for _, sc := range b.eng.store.LoadSchedules() {
		if sc.ID == targetID {
			cp := sc
			existing = &cp
			break
		}
	}
	if existing == nil {
		return "", mcp.ToolError{Message: fmt.Sprintf("未找到定时任务「%s」，请先用 schedule_list 查看", targetID)}
	}
	if existing.BotID != caller.Bot.ID {
		return "", mcp.ToolError{Message: fmt.Sprintf("定时任务「%s」不属于当前 Bot，无权删除", targetID)}
	}
	if b.eng.scheduler != nil {
		if _, err := b.eng.scheduler.Delete(targetID); err != nil {
			return "", err
		}
	} else {
		if _, err := b.eng.store.DeleteSchedule(targetID); err != nil {
			return "", err
		}
		b.notifyStoreChanged()
	}
	return fmt.Sprintf("已删除定时任务「%s」（%s）。", existing.Name, existing.ID), nil
}

func formatScheduleRule(kind protocol.ScheduleKind) string {
	if kind.Type == protocol.ScheduleKindCron && kind.Expression != nil {
		return "cron: " + *kind.Expression
	}
	if kind.Type == protocol.ScheduleKindOnce && kind.FireAt != nil {
		return "once: " + kind.FireAt.Local().Format(scheduleDisplayTimeLayout)
	}
	return kind.Type
}

func formatScheduleDetail(sc protocol.BotSchedule, includePrompt bool) string {
	statusText := "已暂停"
	if sc.Enabled {
		statusText = "已启用"
	}
	modeText := "isolated（独立后台会话）"
	if sc.SessionMode == protocol.ScheduleSessionMain {
		modeText = "main（主会话）"
	}
	nextText := "无"
	if sc.NextFireAt != nil {
		nextText = sc.NextFireAt.Local().Format(scheduleDisplayTimeLayout)
	}
	runsText := fmt.Sprintf("%d", sc.FireCount)
	if sc.MaxRuns != nil {
		runsText = fmt.Sprintf("%d/%d", sc.FireCount, *sc.MaxRuns)
	}
	lines := []string{
		"- id: " + sc.ID,
		"- name: " + sc.Name,
		"- status: " + statusText,
		"- session_mode: " + modeText,
		fmt.Sprintf("- session_rotate_runs: %d（独立会话跑满后换新会话，当前会话已跑 %d 轮）", schedule.EffectiveSessionRotateRuns(sc), sc.SessionRuns),
		"- rule: " + formatScheduleRule(sc.Kind),
		"- next_fire_at: " + nextText,
		"- runs: " + runsText,
	}
	if sc.DeliveryThreadID != "" {
		lines = append(lines, "- delivery_thread: "+sc.DeliveryThreadID)
	}
	if sc.LastFiredAt != nil {
		lastStatus := "未知"
		if sc.LastStatus != nil {
			if sc.LastStatus.Type == protocol.ScheduleRunTriggered {
				lastStatus = "已触发"
			} else if sc.LastStatus.Type == protocol.ScheduleRunFailed {
				msg := ""
				if sc.LastStatus.Message != nil {
					msg = *sc.LastStatus.Message
				}
				lastStatus = fmt.Sprintf("失败（%s）", msg)
			}
		}
		lines = append(lines, fmt.Sprintf("- last_fired_at: %s（%s）", sc.LastFiredAt.Local().Format(scheduleDisplayTimeLayout), lastStatus))
	}
	if includePrompt {
		lines = append(lines, "- prompt:\n"+sc.Prompt)
	}
	return strings.Join(lines, "\n")
}

func formatScheduleSummary(sc protocol.BotSchedule, includePrompt bool) string {
	stateTag := "已暂停"
	if sc.Enabled {
		stateTag = "已启用"
	}
	modeTag := "独立会话"
	if sc.SessionMode == protocol.ScheduleSessionMain {
		modeTag = "主会话"
	}
	nextText := "无下次触发"
	if sc.NextFireAt != nil {
		nextText = "下次 " + sc.NextFireAt.Local().Format(scheduleDisplayTimeLayout)
	}
	runsText := fmt.Sprintf("%d", sc.FireCount)
	if sc.MaxRuns != nil {
		runsText = fmt.Sprintf("%d/%d", sc.FireCount, *sc.MaxRuns)
	}
	extras := []string{stateTag, modeTag, formatScheduleRule(sc.Kind), nextText, fmt.Sprintf("已执行 %s 次", runsText)}
	if sc.DeliveryThreadID != "" {
		extras = append(extras, "投递到 "+sc.DeliveryThreadID)
	}
	if sc.LastFiredAt != nil {
		tStr := sc.LastFiredAt.Local().Format(scheduleDisplayTimeLayout)
		if sc.LastStatus != nil && sc.LastStatus.Type == protocol.ScheduleRunFailed {
			msg := ""
			if sc.LastStatus.Message != nil {
				msg = *sc.LastStatus.Message
			}
			extras = append(extras, fmt.Sprintf("上次失败 %s：%s", tStr, msg))
		} else {
			extras = append(extras, "上次 "+tStr)
		}
	}
	summary := fmt.Sprintf("- [%s] %s（%s）", sc.ID, sc.Name, strings.Join(extras, " · "))
	if !includePrompt {
		return summary
	}
	promptLines := strings.Split(sc.Prompt, "\n")
	for i := range promptLines {
		promptLines[i] = "  " + promptLines[i]
	}
	return summary + "\n  prompt:\n" + strings.Join(promptLines, "\n")
}
