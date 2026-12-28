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

// scheduleCallerScopeLocked 解析定时任务作用域：项目会话返回所属活跃项目，非项目会话返回 nil（Bot 级）。
func (b *engineMCPBackend) scheduleCallerScopeLocked(caller mcp.Caller) (*protocol.Project, error) {
	th, _, ok := b.eng.findThreadLocked(caller.ThreadID)
	if !ok {
		return nil, mcp.ToolError{Message: "当前会话已失效或已被新代次替换，已丢弃本次调用"}
	}
	projectID := ptrValue(th.ProjectID)
	if projectID == "" {
		return nil, nil
	}
	project, ok := b.eng.findProjectLocked(projectID)
	if !ok {
		return nil, mcp.ToolError{Message: fmt.Sprintf("项目不存在：%s", projectID)}
	}
	if project.Status != protocol.ProjectStatusActive {
		return nil, mcp.ToolError{Message: fmt.Sprintf("项目「%s」已归档或正在归档，定时任务不可用", project.Name)}
	}
	return &project, nil
}

// inScheduleScope 判断定时任务是否属于调用方作用域。
func inScheduleScope(caller mcp.Caller, project *protocol.Project, sc protocol.BotSchedule) bool {
	if project == nil {
		return sc.ProjectIDValue() == "" && sc.BotID == caller.Bot.ID
	}
	return sc.ProjectIDValue() == project.ID
}

// scheduleExecutorLabelLocked 返回定时任务执行人的展示文案（名称 + ID）。
func (b *engineMCPBackend) scheduleExecutorLabelLocked(botID string) string {
	if bot, ok := b.eng.findBotLocked(botID); ok && strings.TrimSpace(bot.Name) != "" {
		return fmt.Sprintf("%s（%s）", bot.Name, bot.ID)
	}
	return botID
}

func (b *engineMCPBackend) ScheduleCreate(_ context.Context, caller mcp.Caller, params mcp.ScheduleCreateParams) (string, error) {
	var item protocol.BotSchedule
	var executorLabel string
	var createErr error
	if !b.eng.doSync(func() {
		if createErr = b.validateCallerLocked(caller); createErr != nil {
			return
		}
		project, scopeErr := b.scheduleCallerScopeLocked(caller)
		if scopeErr != nil {
			createErr = scopeErr
			return
		}
		executor := caller.Bot
		if params.Bot != nil && strings.TrimSpace(*params.Bot) != "" {
			target, err := b.findBotByNameOrID(*params.Bot)
			if err != nil {
				createErr = err
				return
			}
			if target.ID != caller.Bot.ID {
				if project == nil || project.LeadBotID != caller.Bot.ID {
					createErr = mcp.ToolError{Message: "只有项目会话中的项目 Lead 可以指定其他成员作为定时任务执行人"}
					return
				}
				if !isBotProjectMember(*project, target) {
					createErr = mcp.ToolError{Message: fmt.Sprintf("「%s」不是项目「%s」成员，不能作为执行人", target.Name, project.Name)}
					return
				}
			}
			executor = target
		}
		var projectID *string
		if project != nil {
			pid := project.ID
			projectID = &pid
		}
		item, createErr = schedule.BuildNewSchedule(schedule.CreateParams{
			BotID:             executor.ID,
			ProjectID:         projectID,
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
		if createErr != nil {
			createErr = mcp.ToolError{Message: createErr.Error()}
			return
		}
		bot, ok := b.eng.findBotLocked(executor.ID)
		if !ok {
			createErr = fmt.Errorf("Bot 不存在")
			return
		}
		if createErr = b.eng.deliveryTargetErrLocked(executor.ID, item.DeliveryThreadID); createErr != nil {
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
		if err := b.eng.commitOnLoop(func(tx *txSession) error { return tx.CreateSchedule(item) }); err != nil {
			createErr = err
			return
		}
		if item.ProjectIDValue() != "" {
			executorLabel = b.scheduleExecutorLabelLocked(item.BotID)
		}
		b.eng.reloadSchedulesLocked(true, false)
		b.eng.reloadLocked(true)
		b.eng.completeRepliedTasksLocked()
	}) {
		return "", mcp.ToolError{Message: "引擎正在停止"}
	}
	if createErr != nil {
		return "", createErr
	}
	return "已创建定时任务：\n" + formatScheduleDetail(item, false, executorLabel), nil
}

func (b *engineMCPBackend) ScheduleList(_ context.Context, caller mcp.Caller, params mcp.ScheduleListParams) (string, error) {
	var out string
	var listErr error
	if !b.eng.doSync(func() {
		if listErr = b.validateCallerLocked(caller); listErr != nil {
			return
		}
		project, scopeErr := b.scheduleCallerScopeLocked(caller)
		if scopeErr != nil {
			listErr = scopeErr
			return
		}
		items := append([]protocol.BotSchedule(nil), b.eng.schedules...)
		labelFor := func(sc protocol.BotSchedule) string {
			if project == nil {
				return ""
			}
			return b.scheduleExecutorLabelLocked(sc.BotID)
		}
		if params.ID != nil && strings.TrimSpace(*params.ID) != "" {
			targetID := strings.TrimSpace(*params.ID)
			for _, sc := range items {
				if sc.ID != targetID {
					continue
				}
				if !inScheduleScope(caller, project, sc) {
					if project == nil {
						listErr = mcp.ToolError{Message: fmt.Sprintf("定时任务「%s」不属于当前 Bot，无权查看", targetID)}
					} else {
						listErr = mcp.ToolError{Message: fmt.Sprintf("定时任务「%s」不属于当前项目，无权查看", targetID)}
					}
					return
				}
				out = formatScheduleDetail(sc, true, labelFor(sc))
				return
			}
			listErr = mcp.ToolError{Message: fmt.Sprintf("未找到定时任务「%s」，请先用 schedule_list 查看", targetID)}
			return
		}
		var owned []protocol.BotSchedule
		for _, sc := range items {
			if (params.IncludeDisabled || sc.Enabled) && inScheduleScope(caller, project, sc) {
				owned = append(owned, sc)
			}
		}
		scopeLabel := fmt.Sprintf("当前「%s」", caller.Bot.Name)
		if project != nil {
			scopeLabel = fmt.Sprintf("项目「%s」", project.Name)
		}
		if len(owned) == 0 {
			if params.IncludeDisabled {
				out = fmt.Sprintf("%s还没有定时任务。", scopeLabel)
			} else {
				out = fmt.Sprintf("%s没有已启用的定时任务。", scopeLabel)
			}
			return
		}
		lines := make([]string, len(owned))
		for i, sc := range owned {
			lines[i] = formatScheduleSummary(sc, params.IncludePrompt, labelFor(sc))
		}
		out = strings.Join(lines, "\n")
	}) {
		return "", mcp.ToolError{Message: "引擎正在停止"}
	}
	if listErr != nil {
		return "", listErr
	}
	return out, nil
}

func (b *engineMCPBackend) ScheduleUpdate(_ context.Context, caller mcp.Caller, params mcp.ScheduleUpdateParams) (string, error) {
	targetID := strings.TrimSpace(params.ID)
	if targetID == "" {
		return "", mcp.ToolError{Message: "id 不能为空"}
	}
	var prev, updated protocol.BotSchedule
	var executorLabel string
	var updateErr error
	if !b.eng.doSync(func() {
		if updateErr = b.validateCallerLocked(caller); updateErr != nil {
			return
		}
		project, scopeErr := b.scheduleCallerScopeLocked(caller)
		if scopeErr != nil {
			updateErr = scopeErr
			return
		}
		apply := func(existing protocol.BotSchedule) (protocol.BotSchedule, error) {
			if !inScheduleScope(caller, project, existing) {
				if project == nil {
					return protocol.BotSchedule{}, mcp.ToolError{Message: fmt.Sprintf("定时任务「%s」不属于当前 Bot，无权修改", targetID)}
				}
				return protocol.BotSchedule{}, mcp.ToolError{Message: fmt.Sprintf("定时任务「%s」不属于当前项目，无权修改", targetID)}
			}
			if project != nil {
				if existing.BotID != caller.Bot.ID && project.LeadBotID != caller.Bot.ID {
					return protocol.BotSchedule{}, mcp.ToolError{Message: "只有执行人本人或项目 Lead 可以修改该定时任务"}
				}
				if eligible, reason := b.eng.scheduleEligibleLocked(existing); !eligible {
					return protocol.BotSchedule{}, mcp.ToolError{Message: reason}
				}
			}
			if params.DeliveryThreadID != nil {
				if existing.ProjectIDValue() != "" && strings.TrimSpace(*params.DeliveryThreadID) != "" {
					return protocol.BotSchedule{}, mcp.ToolError{Message: "项目定时任务不支持指定投递会话"}
				}
				if err := b.eng.deliveryTargetErrLocked(existing.BotID, *params.DeliveryThreadID); err != nil {
					return protocol.BotSchedule{}, err
				}
			}
			result, err := schedule.ApplyUpdate(existing, schedule.UpdateParams{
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
			return result, nil
		}
		if b.eng.scheduler != nil {
			prev, updated, updateErr = b.eng.scheduler.UpdateWithoutNotify(targetID, apply)
			if updateErr == nil {
				// 写盘成功即刷新镜像广播，避免后续排队请求读到旧 e.schedules
				b.eng.reloadSchedulesLocked(true, false)
			}
		} else {
			for _, sc := range b.eng.store.LoadSchedules() {
				if sc.ID != targetID {
					continue
				}
				prev = sc
				updated, updateErr = apply(sc)
				if updateErr != nil {
					return
				}
				updateErr = b.eng.commitOnLoop(func(tx *txSession) error { return tx.UpsertSchedule(updated) })
				if updateErr == nil {
					b.eng.reloadSchedulesLocked(true, false)
				}
				return
			}
			updateErr = schedule.ErrScheduleNotFound
		}
		if updateErr == nil && updated.ProjectIDValue() != "" {
			executorLabel = b.scheduleExecutorLabelLocked(updated.BotID)
		}
	}) {
		return "", mcp.ToolError{Message: "引擎正在停止"}
	}
	if updateErr != nil {
		if updateErr == schedule.ErrScheduleNotFound {
			return "", mcp.ToolError{Message: fmt.Sprintf("未找到定时任务「%s」，请先用 schedule_list 查看", targetID)}
		}
		return "", updateErr
	}
	if b.eng.scheduler != nil {
		b.eng.scheduler.NotifyUpdated(prev, updated)
	} else {
		b.notifyStoreChanged()
	}
	b.syncScheduleThreadTitle(updated)
	return "已更新定时任务：\n" + formatScheduleDetail(updated, false, executorLabel), nil
}

// syncScheduleThreadTitle 同步定时任务会话标题与任务名称一致。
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
	targetID := strings.TrimSpace(id)
	if targetID == "" {
		return "", mcp.ToolError{Message: "id 不能为空"}
	}
	var existing *protocol.BotSchedule
	var actionErr error
	if !b.eng.doSync(func() {
		if actionErr = b.validateCallerLocked(caller); actionErr != nil {
			return
		}
		project, scopeErr := b.scheduleCallerScopeLocked(caller)
		if scopeErr != nil {
			actionErr = scopeErr
			return
		}
		for _, sc := range b.eng.schedules {
			if sc.ID == targetID {
				cp := sc
				existing = &cp
				break
			}
		}
		if existing == nil {
			actionErr = mcp.ToolError{Message: fmt.Sprintf("未找到定时任务「%s」，请先用 schedule_list 查看", targetID)}
			return
		}
		if !inScheduleScope(caller, project, *existing) {
			if project == nil {
				actionErr = mcp.ToolError{Message: fmt.Sprintf("定时任务「%s」不属于当前 Bot，无权删除", targetID)}
			} else {
				actionErr = mcp.ToolError{Message: fmt.Sprintf("定时任务「%s」不属于当前项目，无权删除", targetID)}
			}
			return
		}
		if project != nil && existing.BotID != caller.Bot.ID && project.LeadBotID != caller.Bot.ID {
			actionErr = mcp.ToolError{Message: "只有执行人本人或项目 Lead 可以删除该定时任务"}
		}
	}) {
		return "", mcp.ToolError{Message: "引擎正在停止"}
	}
	if actionErr != nil {
		return "", actionErr
	}
	if b.eng.scheduler != nil {
		if _, err := b.eng.scheduler.Delete(targetID); err != nil {
			return "", err
		}
	} else {
		if err := b.eng.commitOnLoop(func(tx *txSession) error {
			_, txErr := tx.DeleteSchedule(targetID)
			return txErr
		}); err != nil {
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

func formatScheduleDetail(sc protocol.BotSchedule, includePrompt bool, executorLabel string) string {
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
	}
	if executorLabel != "" {
		lines = append(lines, "- executor: "+executorLabel)
	}
	lines = append(lines,
		"- status: "+statusText,
		"- session_mode: "+modeText,
		fmt.Sprintf("- session_rotate_runs: %d（独立会话跑满后换新会话，当前会话已跑 %d 轮）", schedule.EffectiveSessionRotateRuns(sc), sc.SessionRuns),
		"- rule: "+formatScheduleRule(sc.Kind),
		"- next_fire_at: "+nextText,
		"- runs: "+runsText,
	)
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

func formatScheduleSummary(sc protocol.BotSchedule, includePrompt bool, executorLabel string) string {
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
	if executorLabel != "" {
		extras = append(extras, "执行人 "+executorLabel)
	}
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
