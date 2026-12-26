package engine

import (
	"context"
	"fmt"
	"os"
	"strings"
	"time"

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
	// maxSubagentDeliverableRunes 交付文件摘要写入共享板时的最大字符（rune）数。
	maxSubagentDeliverableRunes = 4000
	// subagentDeliverableHintFormat 附加在异步子代理初始任务末尾的交付文件提示模板。
	subagentDeliverableHintFormat = "---\n（异步汇报提示：本轮完成后，请将精简的最终结论写入交付文件 `%s`，可直接覆盖写入；若未写入或未更新，将自动截取终端末尾输出作为汇报。）"
	// subagentDeliverableSummaryLabel 采用交付文件内容时的摘要标签。
	subagentDeliverableSummaryLabel = "交付文件摘要"
	// subagentTailSummaryLabel 兜底采用终端截尾输出时的摘要标签。
	subagentTailSummaryLabel = "最近输出摘要"
	// subagentStartingGrace 启动意图超过此时长仍无对应终端时视为启动中途崩溃，静默回滚登记。
	subagentStartingGrace = 2 * time.Minute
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
func (e *Engine) resolveAsyncSubagentBoardRoot(caller protocol.Bot, termName string, explicitTaskID *string) (rootID string, parentIDStr string) {
	parentTaskID := ""
	if explicitTaskID != nil {
		parentTaskID = strings.TrimSpace(*explicitTaskID)
	}
	parent := e.resolveParentTaskForBotSend(caller.ID, parentTaskID)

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
		e.ensureRootBoardSeeded(*parent, rootID)
	}
	return rootID, parentIDStr
}

// registerAsyncSubagentWatch 在启动终端前先持久化登记异步子代理的执行意图（追踪状态与可选交付文件路径）。
func (e *Engine) registerAsyncSubagentWatch(
	caller protocol.Bot,
	termName string,
	agentID string,
	cwd string,
	rootID string,
	parentIDStr string,
	deliverablePath string,
) {
	e.ensureBoardCoordinator(rootID, caller.ID)
	now := protocol.NewTimestamp(e.clock().UTC())
	_, _, _ = e.store.UpdateBoardState(rootID, func(state *store.BoardState) bool {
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
		}
		return true
	})
}

// recordAsyncSubagentDispatch 在异步子代理终端启动成功后写入共享板的派发条目。
func (e *Engine) recordAsyncSubagentDispatch(
	caller protocol.Bot,
	termName string,
	agentID string,
	cwd string,
	taskPrompt string,
	rootID string,
	parentIDStr string,
) {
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
}

// markAsyncSubagentStarted 在首条任务投递成功后结束启动中状态并记录基线 turn。
func (e *Engine) markAsyncSubagentStarted(rootID, subagentID string, initialTurn *int) {
	awaitTurn := 0
	if initialTurn != nil && *initialTurn > 0 {
		awaitTurn = *initialTurn
	}
	_, _, _ = e.store.UpdateBoardState(rootID, func(state *store.BoardState) bool {
		w, exists := state.Subagents[subagentID]
		if !exists {
			return false
		}
		changed := false
		if w.Starting {
			w.Starting = false
			changed = true
		}
		if w.AwaitTurnAfter != awaitTurn {
			w.AwaitTurnAfter = awaitTurn
			changed = true
		}
		if !changed {
			return false
		}
		state.Subagents[subagentID] = w
		return true
	})
}

// rollbackAsyncSubagentWatch 在异步子代理启动失败时回滚已登记的追踪记录。
func (e *Engine) rollbackAsyncSubagentWatch(rootID, subagentID string) {
	if strings.TrimSpace(rootID) == "" {
		return
	}
	_, _, _ = e.store.UpdateBoardState(rootID, func(state *store.BoardState) bool {
		if state.Subagents == nil {
			return false
		}
		if _, exists := state.Subagents[subagentID]; !exists {
			return false
		}
		delete(state.Subagents, subagentID)
		return true
	})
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

		// 启动意图尚未收尾：终端已存活则等待启动完成；超过宽限期仍不存在说明启动中途崩溃，静默回滚登记
		if watch.Starting {
			if _, alive := liveByName[subagentID]; alive {
				continue
			}
			if watch.StartedAt == nil || e.clock().UTC().Sub(watch.StartedAt.Time) >= subagentStartingGrace {
				e.rollbackAsyncSubagentWatch(rootID, subagentID)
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
					if modNano > w.LastReportedFileModNano {
						w.LastReportedFileModNano = modNano
					}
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
				label, summary, modNano := e.subagentReportSummary(ctx, rootID, watch)
				headline := "已完成本轮工作"
				if info.Status.ErrorMessage != nil && strings.TrimSpace(*info.Status.ErrorMessage) != "" {
					headline = "本轮执行出错：" + strings.TrimSpace(*info.Status.ErrorMessage)
				}
				text := formatSubagentBoardReport(info, headline, label, summary)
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
					if modNano > w.LastReportedFileModNano {
						w.LastReportedFileModNano = modNano
					}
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

		label, summary, modNano := e.subagentReportSummary(ctx, rootID, watch)
		_, _, _ = e.store.UpdateBoardState(rootID, func(state *store.BoardState) bool {
			w, exists := state.Subagents[subagentID]
			if !exists || w.Completed {
				return false
			}
			w.Completed = true
			if modNano > w.LastReportedFileModNano {
				w.LastReportedFileModNano = modNano
			}
			state.Subagents[subagentID] = w
			return true
		})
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
