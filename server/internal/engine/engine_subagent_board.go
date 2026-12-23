package engine

import (
	"context"
	"fmt"
	"strings"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

// 异步编码子代理挂板回报相关常量。
const (
	// subagentBoardTailLines 异步子代理触发上板时默认读取的终端尾部行数。
	subagentBoardTailLines = 40
	// maxSubagentBoardOutputRunes 异步子代理尾部输出写入共享板时的最大字符（rune）数。
	maxSubagentBoardOutputRunes = 1500
	// subagentBoardSenderPrefix 异步子代理在共享板条目中的发送方前缀。
	subagentBoardSenderPrefix = "Subagent/"
)

// registerAsyncSubagentWatch 将异步启动的编码子代理挂载到协作板（按需懒建板并记录追踪状态）。
func (e *Engine) registerAsyncSubagentWatch(
	caller protocol.Bot,
	termName string,
	agentID string,
	cwd string,
	taskPrompt string,
	explicitTaskID *string,
	initialTurn *int,
) string {
	parentTaskID := ""
	if explicitTaskID != nil {
		parentTaskID = strings.TrimSpace(*explicitTaskID)
	}
	parent := e.resolveParentTaskForBotSend(caller.ID, parentTaskID)

	rootID := termName
	parentIDStr := ""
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
		e.ensureRootBoardSeeded(*parent, rootID)
	}

	awaitTurn := 0
	if initialTurn != nil && *initialTurn > 0 {
		awaitTurn = *initialTurn
	}
	now := protocol.NewTimestamp(e.clock().UTC())
	_, _, _ = e.store.AppendBoardEntry(rootID, store.BoardEntry{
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
	e.ensureBoardCoordinator(rootID, caller.ID)

	_, _, _ = e.store.UpdateBoardState(rootID, func(state *store.BoardState) bool {
		if state.Subagents == nil {
			state.Subagents = map[string]store.SubagentWatch{}
		}
		state.Subagents[termName] = store.SubagentWatch{
			SubagentID:     termName,
			OwnerBotID:     caller.ID,
			AgentID:        agentID,
			CWD:            cwd,
			ParentTaskID:   parentIDStr,
			AwaitTurnAfter: awaitTurn,
		}
		return true
	})
	return rootID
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
		if !exists {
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

// unregisterAsyncSubagentWatch 在父 Bot 主动调用 subagent_stop 清理终端时注销追踪，避免发送冗余退出提醒。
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
			liveByName[item.Name] = item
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

		if info, alive := liveByName[subagentID]; alive {
			curTurn := subagentEffectiveTurn(info)

			// 1. 阻塞等待人工/父 Bot 确认
			if info.Status.State == protocol.BotStateBlocked {
				if watch.LastBlockedNotified {
					continue
				}
				tail := e.readSubagentTailSummary(ctx, subagentID)
				text := formatSubagentBoardReport(info, "进入阻塞等待处理", tail)
				dedupKey := fmt.Sprintf("subagent-blocked:%s:%d", subagentID, curTurn)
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
				_, _, _ = e.store.UpdateBoardState(rootID, func(state *store.BoardState) bool {
					w, exists := state.Subagents[subagentID]
					if !exists || w.LastBlockedNotified {
						return false
					}
					w.LastBlockedNotified = true
					state.Subagents[subagentID] = w
					return true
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
					if !exists || !w.LastBlockedNotified {
						return false
					}
					w.LastBlockedNotified = false
					state.Subagents[subagentID] = w
					return true
				})
			}

			// 2. 本轮已完成（回到 idle 且 turn 超过投递基线与上次已汇报轮次）
			if info.Status.State == protocol.BotStateIdle && curTurn > watch.AwaitTurnAfter && curTurn > watch.LastReportedTurn {
				tail := e.readSubagentTailSummary(ctx, subagentID)
				headline := "已完成本轮工作"
				if info.Status.ErrorMessage != nil && strings.TrimSpace(*info.Status.ErrorMessage) != "" {
					headline = "本轮执行出错：" + strings.TrimSpace(*info.Status.ErrorMessage)
				}
				text := formatSubagentBoardReport(info, headline, tail)
				dedupKey := fmt.Sprintf("subagent-turn:%s:%d", subagentID, curTurn)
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
				_, _, _ = e.store.UpdateBoardState(rootID, func(state *store.BoardState) bool {
					w, exists := state.Subagents[subagentID]
					if !exists {
						return false
					}
					if curTurn > w.LastReportedTurn {
						w.LastReportedTurn = curTurn
					}
					w.LastBlockedNotified = false
					state.Subagents[subagentID] = w
					return true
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

		// 3. 子代理已不在存活列表中（进程自行结束或异常退出）
		finalInfo := protocol.SubagentTerminalInfo{
			Name:    subagentID,
			AgentID: watch.AgentID,
			CWD:     watch.CWD,
			IsLive:  false,
		}
		if probed := e.runtime.GetSubagentInfo(ctx, subagentID); probed != nil {
			finalInfo = *probed
		}
		alreadyReportedClean := watch.LastReportedTurn > watch.AwaitTurnAfter &&
			(finalInfo.Status.ExitCode == nil || *finalInfo.Status.ExitCode == 0) &&
			(finalInfo.Status.ErrorMessage == nil || strings.TrimSpace(*finalInfo.Status.ErrorMessage) == "")

		_, _, _ = e.store.UpdateBoardState(rootID, func(state *store.BoardState) bool {
			w, exists := state.Subagents[subagentID]
			if !exists || w.Completed {
				return false
			}
			w.Completed = true
			state.Subagents[subagentID] = w
			return true
		})
		if alreadyReportedClean {
			continue
		}

		tail := e.readSubagentTailSummary(ctx, subagentID)
		headline := "已退出"
		if finalInfo.Status.ExitCode != nil && *finalInfo.Status.ExitCode != 0 {
			headline = fmt.Sprintf("异常退出（exit=%d）", *finalInfo.Status.ExitCode)
		} else if finalInfo.Reason != nil && strings.TrimSpace(*finalInfo.Reason) != "" {
			headline = fmt.Sprintf("已退出（%s）", strings.TrimSpace(*finalInfo.Reason))
		}
		text := formatSubagentBoardReport(finalInfo, headline, tail)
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
			_, _ = e.enqueueOrDeliverBoardWakeLocked(
				act.rootID,
				owner,
				owner.ID,
				nil,
				act.subagentID,
				0,
				act.text,
				false,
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

func (e *Engine) readSubagentTailSummary(ctx context.Context, subagentID string) string {
	out := strings.TrimSpace(e.runtime.ReadTerminalOutput(ctx, subagentID, subagentBoardTailLines))
	if out == "" {
		return ""
	}
	return truncateRunes(out, maxSubagentBoardOutputRunes)
}

func formatSubagentBoardReport(info protocol.SubagentTerminalInfo, headline, tail string) string {
	var b strings.Builder
	fmt.Fprintf(&b, "异步编码子代理 `%s`（%s · cwd: %s）%s。", info.Name, info.AgentID, info.CWD, headline)
	if info.Status.Blocked != nil {
		msg := "等待输入或授权"
		if info.Status.Blocked.Message != nil && strings.TrimSpace(*info.Status.Blocked.Message) != "" {
			msg = strings.TrimSpace(*info.Status.Blocked.Message)
		}
		fmt.Fprintf(&b, "\n阻塞原因（%s）：%s", info.Status.Blocked.Kind, msg)
	}
	if tail != "" {
		fmt.Fprintf(&b, "\n\n最近输出摘要：\n```\n%s\n```", tail)
	}
	if info.IsLive {
		b.WriteString("\n\n如需继续追问请调用 `subagent_send`，查看更多输出请调用 `subagent_read`，验收完成后请调用 `subagent_stop` 清理。")
	}
	return b.String()
}
