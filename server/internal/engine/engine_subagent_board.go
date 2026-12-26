package engine

import (
	"context"
	"fmt"
	"log"
	"os"
	"strings"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
	"github.com/maskzh/lulubot/server/internal/util"
)

// 异步编码子代理挂板回报相关常量。
const (
	// subagentBoardTailLines 异步子代理触发上板时默认读取的终端尾部行数。
	subagentBoardTailLines = 40
	// maxSubagentBoardOutputRunes 异步子代理尾部输出写入共享板时的最大字符（rune）数。
	maxSubagentBoardOutputRunes = 1500
	// subagentBoardSenderPrefix 异步子代理在共享板条目中的发送方前缀。
	subagentBoardSenderPrefix = "Subagent/"
	// maxSubagentDeliverableRunes 交付文件摘要写入共享板时的最大字符（rune）数。
	maxSubagentDeliverableRunes = 4000
	// subagentDeliverableHintFormat 附加在异步子代理初始任务末尾的交付文件提示模板。
	subagentDeliverableHintFormat = "---\n（异步汇报提示：本轮完成后，请将精简的最终结论写入交付文件 `%s`，可直接覆盖写入；若未写入或未更新，将自动截取终端末尾输出作为汇报。）"
	// subagentDeliverableSummaryLabel 采用交付文件内容时的摘要标签。
	subagentDeliverableSummaryLabel = "交付文件摘要"
	// subagentTailSummaryLabel 兜底采用终端截尾输出时的摘要标签。
	subagentTailSummaryLabel = "最近输出摘要"
	// subagentStartingGrace 启动意图超过此时长仍未完成首条任务投递时进入收口或接管判定。
	subagentStartingGrace = 2 * time.Minute
	// subagentStopCleanupTimeout 主动停止或对账清理子代理终端时的独立有界超时。
	subagentStopCleanupTimeout = 20 * time.Second
)

// subagentTailNoiseMarkers 终端 TUI 底部状态栏常见杂音关键词（小写匹配），命中则从尾部剥离。
var subagentTailNoiseMarkers = []string{
	"esc to interrupt",
	"? for shortcuts",
	"shift+tab to cycle",
	"accept edits",
	"bypass permissions",
	"auto-compact",
	"ctrl+o to expand",
	"ctrl+r to",
	"context left",
	"newline ·",
}

// resolveAsyncSubagentBoardRoot 解析异步子代理所属共享板根任务 ID，并补齐根任务 RootTaskID 与初始看板条目。
func (e *Engine) resolveAsyncSubagentBoardRoot(caller protocol.Bot, termName string, explicitTaskID *string) (rootID string, parentIDStr string, err error) {
	parentTaskID := ""
	if explicitTaskID != nil {
		parentTaskID = strings.TrimSpace(*explicitTaskID)
	}
	parent := e.resolveParentTaskForBotSend(caller.ID, parentTaskID)
	if parentTaskID != "" && parent == nil {
		return "", "", fmt.Errorf("无效的 task_id「%s」：未找到属于当前 Bot 的有效任务", parentTaskID)
	}

	rootID = termName
	if parent != nil {
		parentIDStr = parent.ID
		if parent.RootTaskID != nil && strings.TrimSpace(*parent.RootTaskID) != "" {
			rootID = *parent.RootTaskID
		} else {
			rootID = parent.ID
			e.mutateTask(parent.ID, func(tk *protocol.DispatchTask) {
				if tk.RootTaskID == nil || strings.TrimSpace(*tk.RootTaskID) == "" {
					r := rootID
					tk.RootTaskID = &r
				}
			})
		}
		if err := e.ensureRootBoardSeeded(*parent, rootID); err != nil {
			return "", "", fmt.Errorf("初始化协作板失败：%w", err)
		}
	}
	if err := store.ValidateBoardRootTaskID(rootID); err != nil {
		return "", "", fmt.Errorf("协作板根任务 ID 不合法：%w", err)
	}
	return rootID, parentIDStr, nil
}

// registerAsyncSubagentWatch 在启动终端前于同一把 store 锁内建板/加载、设协调者并持久化 Starting 执行意图。
func (e *Engine) registerAsyncSubagentWatch(
	caller protocol.Bot,
	termName string,
	agentID string,
	cwd string,
	rootID string,
	parentIDStr string,
	deliverablePath string,
) (string, error) {
	if err := store.ValidateBoardRootTaskID(rootID); err != nil {
		return "", err
	}
	launchID := util.NewUUID()
	now := protocol.NewTimestamp(e.clock().UTC())
	_, updated, err := e.store.UpsertBoardState(rootID, func(state *store.BoardState) bool {
		if state.CoordinatorBotID == "" {
			state.CoordinatorBotID = caller.ID
		}
		if state.Subagents == nil {
			state.Subagents = map[string]store.SubagentWatch{}
		}
		state.Subagents[termName] = store.SubagentWatch{
			SubagentID:      termName,
			OwnerBotID:      caller.ID,
			AgentID:         agentID,
			CWD:             cwd,
			ParentTaskID:    parentIDStr,
			DeliverablePath: deliverablePath,
			Starting:        true,
			StartedAt:       &now,
			LaunchID:        launchID,
		}
		return true
	})
	if err != nil {
		return "", fmt.Errorf("登记异步子代理失败：%w", err)
	}
	if !updated {
		return "", fmt.Errorf("登记异步子代理失败：协作板状态未写入")
	}
	return launchID, nil
}

// recordAsyncSubagentDispatch 在异步子代理首条任务投递成功后写入共享板的派发条目。
func (e *Engine) recordAsyncSubagentDispatch(
	caller protocol.Bot,
	termName string,
	agentID string,
	cwd string,
	taskPrompt string,
	rootID string,
	parentIDStr string,
) error {
	now := protocol.NewTimestamp(e.clock().UTC())
	_, _, err := e.store.AppendBoardEntry(rootID, store.BoardEntry{
		Timestamp:    now,
		Kind:         store.BoardEntryKindDispatch,
		TaskID:       termName,
		ParentTaskID: parentIDStr,
		FromBotID:    caller.ID,
		FromName:     caller.Name,
		TargetName:   termName,
		Text:         fmt.Sprintf("[异步子代理 %s (%s) @ %s] %s", termName, agentID, cwd, strings.TrimSpace(taskPrompt)),
		Depth:        0,
		DedupKey:     "subagent-start:" + termName,
	})
	return err
}

// markAsyncSubagentStarted 在首条任务投递成功后结束启动中状态并记录基线 turn；需通过启动标识校验。
func (e *Engine) markAsyncSubagentStarted(rootID, subagentID, launchID string, initialTurn *int) (bool, error) {
	awaitTurn := 0
	if initialTurn != nil && *initialTurn > 0 {
		awaitTurn = *initialTurn
	}
	_, updated, err := e.store.UpdateBoardState(rootID, func(state *store.BoardState) bool {
		w, exists := state.Subagents[subagentID]
		if !exists || w.Completed || w.Stopping || !w.Starting {
			return false
		}
		if launchID != "" && w.LaunchID != "" && w.LaunchID != launchID {
			return false
		}
		w.Starting = false
		w.AwaitTurnAfter = awaitTurn
		state.Subagents[subagentID] = w
		return true
	})
	return updated, err
}

// rollbackAsyncSubagentWatch 在锁内重验启动/停止状态与本次启动标识后回滚已登记的追踪记录。
func (e *Engine) rollbackAsyncSubagentWatch(rootID, subagentID, launchID string) (bool, error) {
	if strings.TrimSpace(rootID) == "" {
		return false, nil
	}
	_, updated, err := e.store.UpdateBoardState(rootID, func(state *store.BoardState) bool {
		w, exists := state.Subagents[subagentID]
		if !exists || w.Completed || (!w.Starting && !w.Stopping) {
			return false
		}
		if launchID != "" && w.LaunchID != "" && w.LaunchID != launchID {
			return false
		}
		delete(state.Subagents, subagentID)
		return true
	})
	return updated, err
}

// markStartingSubagentStopping 记录启动中超时子代理的停止意图，同时保留 Starting 供成功回滚时复核。
func (e *Engine) markStartingSubagentStopping(rootID, subagentID, launchID string) (bool, error) {
	_, updated, err := e.store.UpdateBoardState(rootID, func(state *store.BoardState) bool {
		w, exists := state.Subagents[subagentID]
		if !exists || w.Completed || !w.Starting || w.Stopping {
			return false
		}
		if launchID != "" && w.LaunchID != "" && w.LaunchID != launchID {
			return false
		}
		w.Stopping = true
		state.Subagents[subagentID] = w
		return true
	})
	return updated, err
}

// markStartingSubagentStopFailed 在清理启动中超时子代理失败后转为待停重试状态，避免长期停留在 Starting。
func (e *Engine) markStartingSubagentStopFailed(rootID, subagentID, launchID string) error {
	_, _, err := e.store.UpdateBoardState(rootID, func(state *store.BoardState) bool {
		w, exists := state.Subagents[subagentID]
		if !exists || w.Completed || !w.Starting || !w.Stopping {
			return false
		}
		if launchID != "" && w.LaunchID != "" && w.LaunchID != launchID {
			return false
		}
		w.Starting = false
		state.Subagents[subagentID] = w
		return true
	})
	return err
}

// markAsyncSubagentStopFailed 在启动失败且清理终端失败后转为待停重试状态（Starting=false，Stopping=true）。
func (e *Engine) markAsyncSubagentStopFailed(rootID, subagentID, launchID string) error {
	_, _, err := e.store.UpdateBoardState(rootID, func(state *store.BoardState) bool {
		w, exists := state.Subagents[subagentID]
		if !exists || w.Completed || (!w.Starting && !w.Stopping) {
			return false
		}
		if launchID != "" && w.LaunchID != "" && w.LaunchID != launchID {
			return false
		}
		w.Starting = false
		w.Stopping = true
		state.Subagents[subagentID] = w
		return true
	})
	return err
}

// markAsyncSubagentStopping 记录主动停止意图以抑制后台扫描的自然退出通知；返回所属协作板根 ID 与是否命中登记。
func (e *Engine) markAsyncSubagentStopping(subagentID string) (string, bool) {
	watched, err := e.store.ListWatchedSubagents()
	if err != nil {
		return "", false
	}
	ref, ok := watched[subagentID]
	if !ok {
		return "", false
	}
	_, updated, _ := e.store.UpdateBoardState(ref.RootTaskID, func(state *store.BoardState) bool {
		w, exists := state.Subagents[subagentID]
		if !exists || w.Completed || w.Stopping {
			return false
		}
		w.Stopping = true
		w.Starting = false
		state.Subagents[subagentID] = w
		return true
	})
	return ref.RootTaskID, updated
}

// stopSubagentWithBoundedContext 使用独立有界上下文停止子代理终端并复核消失。
func (e *Engine) stopSubagentWithBoundedContext(ctx context.Context, name string) error {
	if e.runtime == nil || !e.runtime.IsAvailable() {
		return fmt.Errorf("未配置可用的 herdr 运行时")
	}
	cleanupCtx, cancel := context.WithTimeout(ctx, subagentStopCleanupTimeout)
	defer cancel()
	return e.runtime.StopTerminal(cleanupCtx, name)
}

// stopSubagentTerminal 主动停止子代理终端：先记录停止意图抑制后台自然退出通知，确认停止后再注销 watch，失败保留待重试。
func (e *Engine) stopSubagentTerminal(ctx context.Context, name string) error {
	e.markAsyncSubagentStopping(name)
	if err := e.stopSubagentWithBoundedContext(ctx, name); err != nil {
		return err
	}
	e.unregisterAsyncSubagentWatch(name)
	return nil
}

// finishStoppingSubagent 对已记录停止意图的子代理重试停止，确认消失后在锁内复核并回滚登记。
func (e *Engine) finishStoppingSubagent(ctx context.Context, subagentID, rootID, launchID string) error {
	if err := e.stopSubagentWithBoundedContext(ctx, subagentID); err != nil {
		return err
	}
	_, err := e.rollbackAsyncSubagentWatch(rootID, subagentID, launchID)
	return err
}

// resetAsyncSubagentWatchOnSend 在对已挂板的异步子代理再次发送指令后推进基线 turn，以便下一轮完成后继续自动唤醒。
func (e *Engine) resetAsyncSubagentWatchOnSend(subagentID string, currentTurn int) {
	watched, err := e.store.ListWatchedSubagents()
	if err != nil {
		return
	}
	ref, ok := watched[subagentID]
	if !ok {
		return
	}
	_, _, _ = e.store.UpdateBoardState(ref.RootTaskID, func(state *store.BoardState) bool {
		w, exists := state.Subagents[subagentID]
		if !exists || w.Completed || w.Stopping || w.Starting {
			return false
		}
		nextBaseline := max(w.AwaitTurnAfter, w.LastReportedTurn)
		if currentTurn > nextBaseline {
			nextBaseline = currentTurn
		}
		w.AwaitTurnAfter = nextBaseline
		w.LastBlockedNotified = false
		w.Completed = false
		state.Subagents[subagentID] = w
		return true
	})
}

// unregisterAsyncSubagentWatch 在终端确认停止后注销追踪，避免发送冗余退出提醒。
func (e *Engine) unregisterAsyncSubagentWatch(subagentID string) {
	watched, err := e.store.ListWatchedSubagents()
	if err != nil {
		return
	}
	ref, ok := watched[subagentID]
	if !ok {
		return
	}
	_, _, _ = e.store.UpdateBoardState(ref.RootTaskID, func(state *store.BoardState) bool {
		w, exists := state.Subagents[subagentID]
		if !exists || w.Completed {
			return false
		}
		w.Completed = true
		w.Starting = false
		w.Stopping = false
		state.Subagents[subagentID] = w
		return true
	})
}

// reconcileWatchedSubagents 对比当前存活子代理快照与持久化的异步追踪表，在完成本轮、阻塞或意外退出时写入共享板并唤醒父 Bot。
func (e *Engine) reconcileWatchedSubagents(ctx context.Context, liveByBot map[string][]protocol.SubagentTerminalInfo) {
	if e.runtime == nil {
		return
	}
	watched, err := e.store.ListWatchedSubagents()
	if err != nil || len(watched) == 0 {
		return
	}

	liveByName := make(map[string]protocol.SubagentTerminalInfo)
	for _, list := range liveByBot {
		for _, item := range list {
			if item.IsLive {
				liveByName[item.Name] = item
			}
		}
	}
	allInfos, listErr := e.runtime.ListSubagentsChecked(ctx, "", true)
	listingFailed := listErr != nil
	knownByName := make(map[string]protocol.SubagentTerminalInfo)
	if !listingFailed {
		for _, item := range allInfos {
			knownByName[item.Name] = item
			if item.IsLive {
				if _, exists := liveByName[item.Name]; !exists {
					liveByName[item.Name] = item
				}
			}
		}
	}

	type wakeAction struct {
		rootID     string
		ownerBotID string
		subagentID string
		text       string
	}
	var actions []wakeAction

	for subagentID, ref := range watched {
		watch := ref.Watch
		rootID := ref.RootTaskID

		// 已记录停止意图：重试停止并确认消失后回滚登记，绝不发送自然退出通知
		if watch.Stopping {
			if err := e.finishStoppingSubagent(ctx, subagentID, rootID, watch.LaunchID); err != nil {
				log.Printf("[subagent] 清理待停止子代理 %s 失败，将继续重试：%v", subagentID, err)
			}
			continue
		}

		if watch.Starting {
			info, alive := liveByName[subagentID]
			if alive {
				if watch.StartedAt != nil && e.clock().UTC().Sub(watch.StartedAt.Time) < subagentStartingGrace {
					continue
				}
				curTurn := subagentEffectiveTurn(info)
				if curTurn > 0 {
					turnCopy := curTurn
					if _, err := e.markAsyncSubagentStarted(rootID, subagentID, watch.LaunchID, &turnCopy); err != nil {
						log.Printf("[subagent] 接管超时启动子代理 %s 失败：%v", subagentID, err)
					}
					continue
				}
				claimed, err := e.markStartingSubagentStopping(rootID, subagentID, watch.LaunchID)
				if err != nil || !claimed {
					continue
				}
				if err := e.stopSubagentWithBoundedContext(ctx, subagentID); err != nil {
					_ = e.markStartingSubagentStopFailed(rootID, subagentID, watch.LaunchID)
					log.Printf("[subagent] 清理超时启动子代理 %s 失败，保留待停重试：%v", subagentID, err)
					continue
				}
				_, _ = e.rollbackAsyncSubagentWatch(rootID, subagentID, watch.LaunchID)
				continue
			}
			// 终端未存活：ls 查询失败时不能确认不存在，等待下一轮再对账
			if listingFailed {
				continue
			}
			if watch.StartedAt == nil || e.clock().UTC().Sub(watch.StartedAt.Time) >= subagentStartingGrace {
				_, _ = e.rollbackAsyncSubagentWatch(rootID, subagentID, watch.LaunchID)
			}
			continue
		}

		if info, alive := liveByName[subagentID]; alive {
			curTurn := subagentEffectiveTurn(info)

			// 1. 阻塞等待人工/父 Bot 确认
			if info.Status.State == protocol.BotStateBlocked {
				if watch.LastBlockedNotified {
					continue
				}
				label, summary, modNano := e.subagentReportSummary(ctx, rootID, watch)
				text := formatSubagentBoardReport(info, "进入阻塞等待处理", label, summary)
				dedupKey := fmt.Sprintf("subagent-blocked:%s:%d", subagentID, curTurn)
				_, claimed, updateErr := e.store.UpdateBoardState(rootID, func(state *store.BoardState) bool {
					w, exists := state.Subagents[subagentID]
					if !exists || w.Completed || w.Starting || w.Stopping || w.LastBlockedNotified {
						return false
					}
					w.LastBlockedNotified = true
					if modNano > w.LastReportedFileModNano {
						w.LastReportedFileModNano = modNano
					}
					state.Subagents[subagentID] = w
					return true
				})
				if updateErr != nil || !claimed {
					continue
				}
				_, inserted, appendErr := e.store.AppendBoardEntry(rootID, store.BoardEntry{
					Timestamp:    protocol.NewTimestamp(e.clock().UTC()),
					Kind:         store.BoardEntryKindSubagent,
					TaskID:       subagentID,
					ParentTaskID: watch.ParentTaskID,
					FromName:     subagentBoardSenderPrefix + subagentID,
					TargetBotID:  watch.OwnerBotID,
					TargetName:   e.botNameByID(watch.OwnerBotID),
					Text:         text,
					DedupKey:     dedupKey,
				})
				if appendErr == nil && inserted {
					actions = append(actions, wakeAction{
						rootID:     rootID,
						ownerBotID: watch.OwnerBotID,
						subagentID: subagentID,
						text:       text,
					})
				}
				continue
			}

			// 离开阻塞态后重置阻塞提醒标记
			if watch.LastBlockedNotified {
				_, _, _ = e.store.UpdateBoardState(rootID, func(state *store.BoardState) bool {
					w, exists := state.Subagents[subagentID]
					if !exists || w.Completed || w.Starting || w.Stopping || !w.LastBlockedNotified {
						return false
					}
					w.LastBlockedNotified = false
					state.Subagents[subagentID] = w
					return true
				})
			}

			// 2. 本轮已完成（回到 idle 且 turn 超过投递基线与上次已汇报轮次）
			if info.Status.State == protocol.BotStateIdle && curTurn > watch.AwaitTurnAfter && curTurn > watch.LastReportedTurn {
				label, summary, modNano := e.subagentReportSummary(ctx, rootID, watch)
				headline := "已完成本轮工作"
				if info.Status.ErrorMessage != nil && strings.TrimSpace(*info.Status.ErrorMessage) != "" {
					headline = "本轮执行出错：" + strings.TrimSpace(*info.Status.ErrorMessage)
				}
				text := formatSubagentBoardReport(info, headline, label, summary)
				dedupKey := fmt.Sprintf("subagent-turn:%s:%d", subagentID, curTurn)
				_, claimed, updateErr := e.store.UpdateBoardState(rootID, func(state *store.BoardState) bool {
					w, exists := state.Subagents[subagentID]
					if !exists || w.Completed || w.Starting || w.Stopping {
						return false
					}
					if curTurn <= w.LastReportedTurn || curTurn <= w.AwaitTurnAfter {
						return false
					}
					if curTurn > w.LastReportedTurn {
						w.LastReportedTurn = curTurn
					}
					w.LastBlockedNotified = false
					if modNano > w.LastReportedFileModNano {
						w.LastReportedFileModNano = modNano
					}
					state.Subagents[subagentID] = w
					return true
				})
				if updateErr != nil || !claimed {
					continue
				}
				_, inserted, appendErr := e.store.AppendBoardEntry(rootID, store.BoardEntry{
					Timestamp:    protocol.NewTimestamp(e.clock().UTC()),
					Kind:         store.BoardEntryKindSubagent,
					TaskID:       subagentID,
					ParentTaskID: watch.ParentTaskID,
					FromName:     subagentBoardSenderPrefix + subagentID,
					TargetBotID:  watch.OwnerBotID,
					TargetName:   e.botNameByID(watch.OwnerBotID),
					Text:         text,
					DedupKey:     dedupKey,
				})
				if appendErr == nil && inserted {
					actions = append(actions, wakeAction{
						rootID:     rootID,
						ownerBotID: watch.OwnerBotID,
						subagentID: subagentID,
						text:       text,
					})
				}
			}
			continue
		}

		// 3. 子代理已不在存活列表中：必须 hc ls 查询成功且确认终端已退出，才允许取得状态变更权并发退出通知
		if listingFailed {
			continue
		}
		if known, exists := knownByName[subagentID]; exists && known.IsLive {
			continue
		}
		finalInfo := protocol.SubagentTerminalInfo{
			Name:    subagentID,
			AgentID: watch.AgentID,
			CWD:     watch.CWD,
			IsLive:  false,
		}
		if probed := e.runtime.GetSubagentInfo(ctx, subagentID); probed != nil {
			if probed.IsLive {
				continue
			}
			finalInfo = *probed
		}
		alreadyReportedClean := watch.LastReportedTurn > watch.AwaitTurnAfter &&
			(finalInfo.Status.ExitCode == nil || *finalInfo.Status.ExitCode == 0) &&
			(finalInfo.Status.ErrorMessage == nil || strings.TrimSpace(*finalInfo.Status.ErrorMessage) == "")

		label, summary, modNano := e.subagentReportSummary(ctx, rootID, watch)
		_, claimed, updateErr := e.store.UpdateBoardState(rootID, func(state *store.BoardState) bool {
			w, exists := state.Subagents[subagentID]
			if !exists || w.Completed || w.Starting || w.Stopping {
				return false
			}
			w.Completed = true
			if modNano > w.LastReportedFileModNano {
				w.LastReportedFileModNano = modNano
			}
			state.Subagents[subagentID] = w
			return true
		})
		if updateErr != nil || !claimed {
			continue
		}
		if alreadyReportedClean {
			continue
		}

		headline := "已退出"
		if finalInfo.Status.ExitCode != nil && *finalInfo.Status.ExitCode != 0 {
			headline = fmt.Sprintf("异常退出（exit=%d）", *finalInfo.Status.ExitCode)
		} else if finalInfo.Reason != nil && strings.TrimSpace(*finalInfo.Reason) != "" {
			headline = fmt.Sprintf("已退出（%s）", strings.TrimSpace(*finalInfo.Reason))
		}
		text := formatSubagentBoardReport(finalInfo, headline, label, summary)
		_, inserted, appendErr := e.store.AppendBoardEntry(rootID, store.BoardEntry{
			Timestamp:    protocol.NewTimestamp(e.clock().UTC()),
			Kind:         store.BoardEntryKindSubagent,
			TaskID:       subagentID,
			ParentTaskID: watch.ParentTaskID,
			FromName:     subagentBoardSenderPrefix + subagentID,
			TargetBotID:  watch.OwnerBotID,
			TargetName:   e.botNameByID(watch.OwnerBotID),
			Text:         text,
			DedupKey:     "subagent-exit:" + subagentID,
		})
		if appendErr == nil && inserted {
			actions = append(actions, wakeAction{
				rootID:     rootID,
				ownerBotID: watch.OwnerBotID,
				subagentID: subagentID,
				text:       text,
			})
		}
	}

	if len(actions) == 0 {
		return
	}
	e.doSync(func() {
		for _, act := range actions {
			owner, ok := e.findBotLocked(act.ownerBotID)
			if !ok {
				continue
			}
			// 异步子代理汇报直接唤醒父 Bot（SenderBotID 置为 owner.ID 以在 UI 中呈现为居中胶囊而非用户气泡；走忙时 pendingWake 合并拉取）
			// 异步汇报同样计入自动唤醒预算并受熔断保护
			_, _ = e.enqueueOrDeliverBoardWakeLocked(
				act.rootID,
				owner,
				owner.ID,
				nil,
				act.subagentID,
				0,
				act.text,
				true,
			)
		}
	})
}

func subagentEffectiveTurn(info protocol.SubagentTerminalInfo) int {
	if info.Status.Turn != nil && *info.Status.Turn > 0 {
		return *info.Status.Turn
	}
	if info.Turn != nil && *info.Turn > 0 {
		return *info.Turn
	}
	return 0
}

// subagentReportSummary 汇总异步子代理本次汇报的摘要：优先采用有更新的交付文件，否则兜底截尾终端输出。
func (e *Engine) subagentReportSummary(ctx context.Context, rootID string, watch store.SubagentWatch) (label, summary string, reportedModNano int64) {
	reportedModNano = watch.LastReportedFileModNano
	path := e.store.SubagentDeliverablePath(rootID, watch.SubagentID)
	if path != "" {
		if info, err := os.Stat(path); err == nil && info.Mode().IsRegular() && info.Size() > 0 {
			modNano := info.ModTime().UnixNano()
			if modNano > watch.LastReportedFileModNano {
				if data, readErr := os.ReadFile(path); readErr == nil {
					if content := strings.TrimSpace(string(data)); content != "" {
						return subagentDeliverableSummaryLabel, truncateRunes(content, maxSubagentDeliverableRunes), modNano
					}
				}
			}
		}
	}
	return subagentTailSummaryLabel, e.readSubagentTailSummary(ctx, watch.SubagentID), reportedModNano
}

// readSubagentTailSummary 读取异步子代理终端尾部输出，剥离底部 TUI 杂音后保留末尾摘要。
func (e *Engine) readSubagentTailSummary(ctx context.Context, subagentID string) string {
	out := stripSubagentTailNoise(e.runtime.ReadTerminalOutput(ctx, subagentID, subagentBoardTailLines))
	if out == "" {
		return ""
	}
	return truncateRunesTail(out, maxSubagentBoardOutputRunes)
}

// stripSubagentTailNoise 温和剥离终端最底部的空行、横线分隔符、空提示符与 TUI 状态栏杂音。
func stripSubagentTailNoise(raw string) string {
	lines := strings.Split(strings.ReplaceAll(raw, "\r\n", "\n"), "\n")
	end := len(lines)
	for end > 0 && isSubagentTailNoiseLine(lines[end-1]) {
		end--
	}
	return strings.TrimSpace(strings.Join(lines[:end], "\n"))
}

func isSubagentTailNoiseLine(line string) bool {
	trimmed := strings.TrimSpace(line)
	if trimmed == "" || trimmed == ">" || trimmed == "❯" || trimmed == "›" {
		return true
	}
	if isHorizontalRuleLine(trimmed) {
		return true
	}
	lower := strings.ToLower(trimmed)
	for _, marker := range subagentTailNoiseMarkers {
		if strings.Contains(lower, marker) {
			return true
		}
	}
	return false
}

func isHorizontalRuleLine(line string) bool {
	count := 0
	for _, r := range line {
		switch r {
		case '─', '━', '═', '—', '–', '-', '=', '_', '~':
			count++
		default:
			return false
		}
	}
	return count >= 2
}

// truncateRunesTail 保留文本末尾 limit 个 rune，超长时头部加省略号（省略号计入上限）。
func truncateRunesTail(text string, limit int) string {
	trimmed := strings.TrimSpace(text)
	if limit <= 0 {
		return ""
	}
	runes := []rune(trimmed)
	if len(runes) <= limit {
		return trimmed
	}
	keep := limit - len([]rune(boardTruncateSuffix))
	if keep < 0 {
		keep = 0
	}
	return boardTruncateSuffix + string(runes[len(runes)-keep:])
}

func formatSubagentBoardReport(info protocol.SubagentTerminalInfo, headline, summaryLabel, summary string) string {
	var b strings.Builder
	fmt.Fprintf(&b, "异步编码子代理 `%s`（%s · cwd: %s）%s。", info.Name, info.AgentID, info.CWD, headline)
	if info.Status.Blocked != nil {
		msg := "等待输入或授权"
		if info.Status.Blocked.Message != nil && strings.TrimSpace(*info.Status.Blocked.Message) != "" {
			msg = strings.TrimSpace(*info.Status.Blocked.Message)
		}
		fmt.Fprintf(&b, "\n阻塞原因（%s）：%s", info.Status.Blocked.Kind, msg)
	}
	if summary != "" {
		fmt.Fprintf(&b, "\n\n%s：\n```\n%s\n```", summaryLabel, summary)
	}
	if info.IsLive {
		b.WriteString("\n\n如需继续追问请调用 `subagent_send`，查看更多输出请调用 `subagent_read`，验收完成后请调用 `subagent_stop` 清理。")
	}
	return b.String()
}
