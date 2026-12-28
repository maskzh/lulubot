package engine

import (
	"errors"
	"fmt"
	"log"
	"strings"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
	"github.com/maskzh/lulubot/server/internal/util"
)

// ErrRouteUnavailable 回传目标会话不可达（关闭、归档、不存在或成员/身份不匹配）。
var ErrRouteUnavailable = errors.New("回传目标会话不可达")

// boardFailureTurnFallback 失败回流去重键在任务缺少 TurnID 时使用的兜底标记。
const boardFailureTurnFallback = "no-turn"

// failureDedupTurn 返回失败回流去重键使用的轮次标识，空 TurnID 用兜底标记。
func failureDedupTurn(task protocol.DispatchTask) string {
	if turnID := strings.TrimSpace(task.TurnID); turnID != "" {
		return turnID
	}
	return boardFailureTurnFallback
}

// boardWakeSpec 事务内创建看板唤醒任务与 board_deliveries 台账的参数。
type boardWakeSpec struct {
	BoardKey       string
	Target         protocol.Bot
	TargetThreadID string
	StrictRoute    bool
	SenderID       string
	FromBotID      *string
	ParentTaskID   string
	TurnID         string
	RelayDepth     int
	Prompt         string
	DedupKey       string
	CountWake      bool
	Subagent       bool
	EventSeq       int
	TaskIDOverride string
}

func routeUnavailable(strict bool, reason string) error {
	if strict {
		return fmt.Errorf("%w：%s", ErrRouteUnavailable, reason)
	}
	return nil
}

// botNameMirrorLocked 在事务内从内存镜像读取 Bot 名称，避免触发读守卫。
func (e *Engine) botNameMirrorLocked(botID string) string {
	if b, ok := e.findBotLocked(botID); ok {
		return b.Name
	}
	return botID
}

// appendBoardEntryTx 事务内写入看板事件（含项目冻结校验与去重）。
func (e *Engine) appendBoardEntryTx(s *txSession, boardKey string, entry store.BoardEntry) (store.BoardEntry, bool, error) {
	if entry.Kind == store.BoardEntryKindCard {
		return store.BoardEntry{}, false, fmt.Errorf("卡片已停用，事项请用会话承载")
	}
	if isProjectBoardKey(boardKey) {
		project, ok := e.findProjectLocked(boardKey)
		if !ok || project.Status != protocol.ProjectStatusActive {
			return store.BoardEntry{}, false, fmt.Errorf("项目「%s」已归档或正在归档，看板已冻结", boardKey)
		}
	}
	return s.AppendBoardEntry(boardKey, entry)
}

// appendBoardReplyTx 事务内将协作任务回复写入共享板。
func (e *Engine) appendBoardReplyTx(s *txSession, task protocol.DispatchTask, caller protocol.Bot, trimmed, dedupKey string) (store.BoardEntry, bool, error) {
	if strings.TrimSpace(trimmed) == "" {
		return store.BoardEntry{}, false, nil
	}
	if project, ok := e.projectForTaskLocked(task); ok {
		if strings.TrimSpace(ptrValue(task.FromBotID)) == "" {
			return store.BoardEntry{}, false, nil
		}
		callerBot, exists := e.findBotLocked(caller.ID)
		if project.Status != protocol.ProjectStatusActive || !exists || !isBotProjectMember(project, callerBot) {
			return store.BoardEntry{}, false, fmt.Errorf("%w：项目已归档或调用方已不是项目成员", ErrRouteUnavailable)
		}
	}
	return e.appendBoardReplyEntryCoreTx(s, task, caller, trimmed, dedupKey)
}

// appendBoardReplyEntryCoreTx 构造并写入看板回复事件（不做成员校验，供永久不可达兜底保留事件）。
func (e *Engine) appendBoardReplyEntryCoreTx(s *txSession, task protocol.DispatchTask, caller protocol.Bot, trimmed, dedupKey string) (store.BoardEntry, bool, error) {
	if strings.TrimSpace(trimmed) == "" {
		return store.BoardEntry{}, false, nil
	}
	entry := store.BoardEntry{
		Timestamp: protocol.NewTimestamp(e.clock().UTC()), Kind: store.BoardEntryKindReply, TurnID: task.TurnID,
		TaskID: task.ID, ParentTaskID: ptrValue(task.ParentTaskID), FromBotID: caller.ID, FromName: caller.Name,
		FromThreadID: task.ThreadID, TargetBotID: ptrValue(task.FromBotID), TargetThreadID: ptrValue(task.FromThreadID),
		Text: trimmed, Depth: task.RelayDepth, DedupKey: dedupKey,
	}
	if entry.TargetBotID != "" {
		entry.TargetName = e.botNameMirrorLocked(entry.TargetBotID)
	}
	if project, ok := e.projectForTaskLocked(task); ok {
		if strings.TrimSpace(entry.TargetBotID) == "" {
			return store.BoardEntry{}, false, nil
		}
		return e.appendBoardEntryTx(s, project.ID, entry)
	}
	rootID := ptrValue(task.RootTaskID)
	if rootID == "" {
		return store.BoardEntry{}, false, nil
	}
	if entry.TargetBotID != "" {
		for _, m := range parseBoardMentions(trimmed, caller, e.bots) {
			entry.Mentions = append(entry.Mentions, m.Name)
		}
	}
	return e.appendBoardEntryTx(s, rootID, entry)
}

// resolveBoardWakeTargetTx 严格校验唤醒目标会话（身份、开放、项目成员与活跃状态）。
func (e *Engine) resolveBoardWakeTargetTx(boardKey string, target protocol.Bot, preferredThreadID string, strict bool) (string, error) {
	isProject := isProjectBoardKey(boardKey)
	if isProject {
		project, ok := e.findProjectLocked(boardKey)
		if !ok || project.Status != protocol.ProjectStatusActive {
			return "", fmt.Errorf("%w：项目已归档或不存在", ErrRouteUnavailable)
		}
		if !isBotProjectMember(project, target) {
			return "", fmt.Errorf("%w：目标 Bot 已不是项目成员", ErrRouteUnavailable)
		}
		if strict {
			threadID := strings.TrimSpace(preferredThreadID)
			if threadID == "" {
				return "", fmt.Errorf("%w：缺少来源会话 FromThreadID", ErrRouteUnavailable)
			}
			th, _, ok := e.findThreadLocked(threadID)
			if !ok {
				return "", fmt.Errorf("%w：会话 %s 不存在", ErrRouteUnavailable, threadID)
			}
			if th.BotID != target.ID {
				return "", fmt.Errorf("%w：会话 %s 不属于目标 Bot", ErrRouteUnavailable, threadID)
			}
			if ptrValue(th.ProjectID) != project.ID {
				return "", fmt.Errorf("%w：会话 %s 不属于当前项目", ErrRouteUnavailable, threadID)
			}
			if !th.IsOpen() {
				return "", fmt.Errorf("%w：会话 %s 已关闭", ErrRouteUnavailable, threadID)
			}
			if err := e.threadServiceErrLocked(th); err != nil {
				return "", fmt.Errorf("%w：%v", ErrRouteUnavailable, err)
			}
			return th.ID, nil
		}
		threadID := e.boardWakeThreadForBotLocked(project.ID, target.ID, preferredThreadID)
		if threadID == "" {
			return "", fmt.Errorf("%w：项目内没有可用会话", ErrRouteUnavailable)
		}
		th, _, ok := e.findThreadLocked(threadID)
		if !ok || !th.IsOpen() || th.BotID != target.ID || ptrValue(th.ProjectID) != project.ID {
			return "", fmt.Errorf("%w：目标会话不可用", ErrRouteUnavailable)
		}
		if err := e.threadServiceErrLocked(th); err != nil {
			return "", fmt.Errorf("%w：%v", ErrRouteUnavailable, err)
		}
		return th.ID, nil
	}
	if strict {
		threadID := strings.TrimSpace(preferredThreadID)
		if threadID == "" {
			return "", fmt.Errorf("%w：缺少来源会话 FromThreadID", ErrRouteUnavailable)
		}
		th, _, ok := e.findThreadLocked(threadID)
		if !ok {
			return "", fmt.Errorf("%w：会话 %s 不存在", ErrRouteUnavailable, threadID)
		}
		if th.BotID != target.ID {
			return "", fmt.Errorf("%w：会话 %s 不属于目标 Bot", ErrRouteUnavailable, threadID)
		}
		if !th.IsOpen() {
			return "", fmt.Errorf("%w：会话 %s 已关闭，保持关闭不自动重开", ErrRouteUnavailable, threadID)
		}
		if err := e.threadServiceErrLocked(th); err != nil {
			return "", fmt.Errorf("%w：%v", ErrRouteUnavailable, err)
		}
		return th.ID, nil
	}
	threadID := e.boardWakeThreadForBotLocked(boardKey, target.ID, preferredThreadID)
	if threadID == "" {
		return "", fmt.Errorf("%w：目标会话不存在", ErrRouteUnavailable)
	}
	th, _, ok := e.findThreadLocked(threadID)
	if !ok || !th.IsOpen() || th.BotID != target.ID {
		return "", fmt.Errorf("%w：目标会话不可用", ErrRouteUnavailable)
	}
	if err := e.threadServiceErrLocked(th); err != nil {
		return "", fmt.Errorf("%w：%v", ErrRouteUnavailable, err)
	}
	return th.ID, nil
}

// newBoardWakeTaskTx 构造协作唤醒任务；FromThreadID 保持真实来源语义。
func (e *Engine) newBoardWakeTaskTx(boardKey string, target protocol.Bot, targetThreadID, senderID string, fromBotID *string, parentTaskID, turnID string, relayDepth int, prompt, taskID string, now time.Time) protocol.DispatchTask {
	var parentPtr, senderPtr, fromThreadPtr *string
	if strings.TrimSpace(parentTaskID) != "" {
		parentPtr = nonEmptyStringPtr(parentTaskID)
	}
	senderPtr = nonEmptyStringPtr(senderID)
	if fromBotID != nil && strings.TrimSpace(*fromBotID) != "" {
		ft := targetThreadID
		if th, _, ok := e.findThreadLocked(targetThreadID); ok && th.BotID != *fromBotID {
			ft = *fromBotID
		}
		fromThreadPtr = &ft
	}
	summary := prompt
	task := protocol.DispatchTask{
		ID: taskID, BotID: target.ID, BotName: target.Name, Prompt: summary, DisplayPrompt: &summary,
		FromBotID: fromBotID, FromThreadID: fromThreadPtr, SenderBotID: senderPtr, ParentTaskID: parentPtr,
		ThreadID: targetThreadID, TurnID: turnID, RelayDepth: relayDepth, CreatedAt: protocol.NewTimestamp(now),
		Status: protocol.TaskStatusQueued, FollowUps: []protocol.TaskFollowUp{}, PostReplies: []protocol.TaskReply{}, Steps: []protocol.TaskStep{},
	}
	if !isProjectBoardKey(boardKey) {
		rootCopy := boardKey
		task.RootTaskID = &rootCopy
	}
	return task
}

func wakeTaskCompatible(tk protocol.DispatchTask, target protocol.Bot, spec boardWakeSpec) bool {
	if tk.Status != protocol.TaskStatusQueued || tk.BotID != target.ID {
		return false
	}
	if tk.TurnID != spec.TurnID {
		return false
	}
	return equalStrPtr(tk.FromBotID, spec.FromBotID)
}

func (e *Engine) findCompatibleQueuedWakeTaskTx(s *txSession, spec boardWakeSpec, target protocol.Bot, targetThreadID string) (string, error) {
	rows, err := s.ListBoardDeliveries(spec.BoardKey, targetThreadID, []string{"pending", "enqueued"})
	if err != nil {
		return "", err
	}
	for _, row := range rows {
		if row.WakeTaskID == nil || strings.TrimSpace(*row.WakeTaskID) == "" {
			continue
		}
		tk, ok := e.findTaskInTxLocked(s, *row.WakeTaskID)
		if !ok || tk.ThreadID != targetThreadID {
			continue
		}
		if wakeTaskCompatible(tk, target, spec) {
			return tk.ID, nil
		}
	}
	return "", nil
}

// enqueueBoardWakeTx 在同一事务内写入看板事件台账、合并或创建 queued 唤醒任务，并绑定 wake_task_id。
func (e *Engine) enqueueBoardWakeTx(s *txSession, spec boardWakeSpec) (bool, error) {
	if strings.TrimSpace(spec.BoardKey) == "" {
		return false, nil
	}
	now := e.clock().UTC()
	nowMs := now.UnixMilli()
	boardKey := spec.BoardKey
	isProject := isProjectBoardKey(boardKey)
	if isProject {
		project, ok := e.findProjectLocked(boardKey)
		if !ok || project.Status != protocol.ProjectStatusActive {
			return false, routeUnavailable(spec.StrictRoute, "项目已归档或不存在")
		}
	}
	target, ok := e.findBotLocked(spec.Target.ID)
	if !ok {
		return false, routeUnavailable(spec.StrictRoute, "目标 Bot 不存在")
	}
	spec.Target = target
	if isProject {
		project, _ := e.findProjectLocked(boardKey)
		if !isBotProjectMember(project, target) {
			return false, fmt.Errorf("%w：目标 Bot 已不是项目成员", ErrRouteUnavailable)
		}
		if spec.FromBotID != nil && strings.TrimSpace(*spec.FromBotID) != "" {
			req, ok := e.findBotLocked(*spec.FromBotID)
			if !ok || !isBotProjectMember(project, req) {
				return false, fmt.Errorf("%w：上游已不是项目成员", ErrRouteUnavailable)
			}
		}
	}
	targetThreadID, err := e.resolveBoardWakeTargetTx(boardKey, target, spec.TargetThreadID, spec.StrictRoute)
	if err != nil {
		return false, err
	}
	if spec.EventSeq > 0 {
		inserted, err := s.InsertBoardDelivery(store.BoardDelivery{
			BoardKey: boardKey, EventSeq: spec.EventSeq, TargetThreadID: targetThreadID,
			State: "pending", CreatedMs: nowMs, UpdatedMs: nowMs,
		})
		if err != nil {
			return false, err
		}
		if !inserted {
			rows, listErr := s.ListBoardDeliveries(boardKey, targetThreadID, []string{"pending", "enqueued"})
			if listErr != nil {
				return false, listErr
			}
			reusable := false
			for _, row := range rows {
				if row.EventSeq == spec.EventSeq && row.State == "pending" && (row.WakeTaskID == nil || strings.TrimSpace(*row.WakeTaskID) == "") {
					reusable = true
					break
				}
			}
			if !reusable {
				// 同一事件对同一目标会话已登记/已消费，幂等返回
				return false, nil
			}
		}
	}
	turnID := strings.TrimSpace(spec.TurnID)
	if turnID == "" {
		turnID = newTurnID(now)
	}
	dedupKey := strings.TrimSpace(spec.DedupKey)
	if dedupKey == "" {
		dedupKey = fmt.Sprintf("wake:%s:%s:%s", boardKey, turnID, target.ID)
	}
	if spec.CountWake && !spec.Subagent {
		if isProject {
			state, _, err := s.LoadBoardState(boardKey)
			if err != nil {
				return false, err
			}
			if state.CircuitBrokenByTurn[turnID] {
				if spec.EventSeq > 0 {
					_, _ = s.SetBoardDeliveryState(boardKey, spec.EventSeq, targetThreadID, []string{"pending"}, "dropped", nil, nowMs)
				}
				return false, nil
			}
			if spec.RelayDepth > e.maxBoardRelayDepth {
				reason := fmt.Sprintf("协作接力深度已达上限（%d），已停止继续唤醒「%s」，请 lead 收口处理。", e.maxBoardRelayDepth, target.Name)
				_, _ = s.SetBoardDeliveryState(boardKey, spec.EventSeq, targetThreadID, []string{"pending"}, "dropped", nil, nowMs)
				return false, e.triggerBoardCircuitBreakTx(s, boardKey, spec.SenderID, spec.ParentTaskID, turnID, spec.RelayDepth, reason)
			}
			if state.WakeCountByTurn[turnID] >= e.maxBoardWakes {
				reason := fmt.Sprintf("协作自动唤醒次数已达上限（%d），已停止继续唤醒「%s」，请 lead 收口处理。", e.maxBoardWakes, target.Name)
				_, _ = s.SetBoardDeliveryState(boardKey, spec.EventSeq, targetThreadID, []string{"pending"}, "dropped", nil, nowMs)
				return false, e.triggerBoardCircuitBreakTx(s, boardKey, spec.SenderID, spec.ParentTaskID, turnID, spec.RelayDepth, reason)
			}
		} else {
			state, _, err := s.LoadBoardState(boardKey)
			if err != nil {
				return false, err
			}
			if state.CircuitBroken {
				if spec.EventSeq > 0 {
					_, _ = s.SetBoardDeliveryState(boardKey, spec.EventSeq, targetThreadID, []string{"pending"}, "dropped", nil, nowMs)
				}
				return false, nil
			}
			if spec.RelayDepth > e.maxBoardRelayDepth {
				reason := fmt.Sprintf("协作接力深度已达上限（%d），已停止继续唤醒「%s」，请协调者收口处理。", e.maxBoardRelayDepth, target.Name)
				_, _ = s.SetBoardDeliveryState(boardKey, spec.EventSeq, targetThreadID, []string{"pending"}, "dropped", nil, nowMs)
				return false, e.triggerBoardCircuitBreakTx(s, boardKey, spec.SenderID, spec.ParentTaskID, turnID, spec.RelayDepth, reason)
			}
			if state.WakeCount >= e.maxBoardWakes {
				reason := fmt.Sprintf("协作自动唤醒次数已达上限（%d），已停止继续唤醒「%s」，请协调者收口处理。", e.maxBoardWakes, target.Name)
				_, _ = s.SetBoardDeliveryState(boardKey, spec.EventSeq, targetThreadID, []string{"pending"}, "dropped", nil, nowMs)
				return false, e.triggerBoardCircuitBreakTx(s, boardKey, spec.SenderID, spec.ParentTaskID, turnID, spec.RelayDepth, reason)
			}
			_, _, err = s.UpdateBoardState(boardKey, func(st *store.BoardState) bool {
				if st.CircuitBroken {
					return false
				}
				st.WakeCount++
				return true
			})
			if err != nil {
				return false, err
			}
		}
	}
	taskID := strings.TrimSpace(spec.TaskIDOverride)
	if taskID == "" {
		taskID, err = e.findCompatibleQueuedWakeTaskTx(s, spec, target, targetThreadID)
		if err != nil {
			return false, err
		}
	}
	existingTask := false
	if taskID != "" {
		if _, ok := e.findTaskInTxLocked(s, taskID); ok {
			existingTask = true
		}
	}
	if isProject && (spec.CountWake || spec.Subagent) {
		fromID, fromName := spec.SenderID, e.botNameMirrorLocked(spec.SenderID)
		if strings.TrimSpace(spec.SenderID) == "" {
			fromID, fromName = protocol.BoardUserActorID, boardSystemSenderName
		}
		res, inserted, appendErr := e.appendBoardEntryTx(s, boardKey, store.BoardEntry{
			Kind: store.BoardEntryKindWake, TurnID: turnID, TaskID: taskID, ParentTaskID: spec.ParentTaskID,
			FromBotID: fromID, FromName: fromName, TargetBotID: target.ID, TargetName: target.Name,
			TargetThreadID: targetThreadID, Text: truncateRunes(strings.TrimSpace(spec.Prompt), maxBoardEntryRunes),
			Depth: spec.RelayDepth, DedupKey: dedupKey,
		})
		if appendErr != nil {
			return false, appendErr
		}
		if !inserted && strings.TrimSpace(res.TaskID) != "" {
			if _, ok := e.findTaskInTxLocked(s, res.TaskID); ok {
				taskID = res.TaskID
				existingTask = true
			} else if taskID == "" {
				taskID = res.TaskID
			}
		}
	}
	if taskID == "" {
		taskID = makeTaskID(now)
		existingTask = false
	} else if _, ok := e.findTaskInTxLocked(s, taskID); ok {
		existingTask = true
	}
	if !existingTask {
		task := e.newBoardWakeTaskTx(boardKey, target, targetThreadID, spec.SenderID, spec.FromBotID, spec.ParentTaskID, turnID, spec.RelayDepth, spec.Prompt, taskID, now)
		rec, putErr := s.PutTask(task)
		if putErr != nil {
			return false, putErr
		}
		e.applyTaskUpsertMemoryLocked(task, rec.Seq)
		if !s.bootstrap {
			s.AfterCommit(func() { e.flushThreadQueueLocked(targetThreadID) })
		}
	} else {
		existing, _ := e.findTaskInTxLocked(s, taskID)
		switch existing.Status {
		case protocol.TaskStatusQueued, protocol.TaskStatusRunning:
			if !s.bootstrap {
				s.AfterCommit(func() { e.flushThreadQueueLocked(targetThreadID) })
			}
		default:
			if spec.EventSeq > 0 {
				_, _ = s.SetBoardDeliveryState(boardKey, spec.EventSeq, targetThreadID, []string{"pending"}, "dropped", nil, nowMs)
			}
			return false, nil
		}
	}
	if spec.EventSeq > 0 {
		wakeTaskID := taskID
		if _, err := s.SetBoardDeliveryState(boardKey, spec.EventSeq, targetThreadID, []string{"pending"}, "enqueued", &wakeTaskID, nowMs); err != nil {
			return false, err
		}
	}
	return true, nil
}

// triggerBoardCircuitBreakTx 事务内写入熔断系统条目并通知协调者/lead。
func (e *Engine) triggerBoardCircuitBreakTx(s *txSession, boardKey, senderID, parentTaskID, turnID string, depth int, reason string) error {
	if isProjectBoardKey(boardKey) {
		project, ok := e.findProjectLocked(boardKey)
		if !ok || project.Status != protocol.ProjectStatusActive {
			return nil
		}
		if strings.TrimSpace(turnID) == "" {
			turnID = newTurnID(e.clock().UTC())
		}
		res, inserted, err := e.appendBoardEntryTx(s, project.ID, store.BoardEntry{
			Kind: store.BoardEntryKindSystem, TurnID: turnID, FromBotID: protocol.BoardUserActorID, FromName: boardSystemSenderName,
			TaskID: parentTaskID, ParentTaskID: parentTaskID, Text: reason, Depth: depth, DedupKey: protocol.BoardCircuitBreakDedupPrefix + turnID,
		})
		if err != nil {
			return err
		}
		lead, ok := e.findBotLocked(project.LeadBotID)
		if !inserted || !ok || !isBotProjectMember(project, lead) {
			return nil
		}
		threadID := e.boardWakeThreadForBotLocked(project.ID, lead.ID, "")
		if threadID == "" {
			return nil
		}
		_, err = e.enqueueBoardWakeTx(s, boardWakeSpec{
			BoardKey: project.ID, Target: lead, TargetThreadID: threadID, StrictRoute: false, SenderID: senderID, ParentTaskID: parentTaskID, TurnID: turnID,
			RelayDepth: depth, Prompt: reason, CountWake: false, EventSeq: res.Seq,
			DedupKey: "wake:circuit:" + turnID + ":" + lead.ID,
		})
		if err != nil {
			return err
		}
		e.createProjectCircuitBreakSurfaceTx(s, project, lead, threadID, reason)
		return nil
	}
	triggered := false
	var coordinatorID string
	_, _, err := s.UpdateBoardState(boardKey, func(state *store.BoardState) bool {
		coordinatorID = state.CoordinatorBotID
		if state.CircuitBroken {
			return false
		}
		state.CircuitBroken = true
		triggered = true
		return true
	})
	if err != nil {
		return err
	}
	if !triggered {
		return nil
	}
	res, inserted, err := e.appendBoardEntryTx(s, boardKey, store.BoardEntry{
		Timestamp: protocol.NewTimestamp(e.clock().UTC()), Kind: store.BoardEntryKindSystem,
		TaskID: parentTaskID, ParentTaskID: parentTaskID, FromName: boardSystemSenderName, Text: reason, Depth: depth,
		DedupKey: protocol.BoardCircuitBreakDedupPrefix + boardKey,
	})
	if err != nil {
		return err
	}
	coordinator, ok := e.findBotLocked(coordinatorID)
	if coordinatorID == "" || !ok {
		return nil
	}
	coordThreadID := e.boardWakeThreadForBotLocked(boardKey, coordinator.ID, "")
	if coordThreadID == "" {
		return nil
	}
	if inserted {
		_, err = e.enqueueBoardWakeTx(s, boardWakeSpec{
			BoardKey: boardKey, Target: coordinator, TargetThreadID: coordThreadID, SenderID: senderID,
			ParentTaskID: parentTaskID, TurnID: turnID, RelayDepth: depth, Prompt: reason, CountWake: false, EventSeq: res.Seq,
		})
	}
	return err
}

// forwardReplyTx 非协作任务完成时把回复作为 queued 任务精确回传给 FromBotID 的 FromThreadID。
func (e *Engine) forwardReplyTx(s *txSession, task protocol.DispatchTask, strict bool) error {
	if task.FromBotID == nil || strings.TrimSpace(*task.FromBotID) == "" || task.Reply == nil {
		return nil
	}
	requester, ok := e.findBotLocked(strings.TrimSpace(*task.FromBotID))
	if !ok {
		return routeUnavailable(strict, "上游 Bot 不存在")
	}
	now := e.clock().UTC()
	targetThreadID := ptrValue(task.FromThreadID)
	if strings.TrimSpace(targetThreadID) == "" {
		return routeUnavailable(strict, "缺少来源会话 FromThreadID")
	}
	th, _, exists := e.findThreadLocked(targetThreadID)
	if !exists {
		return routeUnavailable(strict, fmt.Sprintf("会话 %s 不存在", targetThreadID))
	}
	if th.BotID != requester.ID {
		return routeUnavailable(strict, fmt.Sprintf("会话 %s 不属于「%s」", targetThreadID, requester.Name))
	}
	if !th.IsOpen() {
		return routeUnavailable(strict, fmt.Sprintf("会话 %s 已关闭，保持关闭不自动重开", targetThreadID))
	}
	if err := e.threadServiceErrLocked(th); err != nil {
		return routeUnavailable(strict, err.Error())
	}
	if projectID := ptrValue(th.ProjectID); projectID != "" {
		project, found := e.findProjectLocked(projectID)
		if !found || project.Status != protocol.ProjectStatusActive {
			return routeUnavailable(strict, "会话所属项目已归档")
		}
		sender, ok := e.findBotLocked(task.BotID)
		if !ok || !isBotProjectMember(project, sender) || !isBotProjectMember(project, requester) {
			return routeUnavailable(strict, "协作双方已不是项目成员")
		}
	}
	summary := task.Reply.Text
	senderID := task.BotID
	var rootTaskID *string
	if task.RootTaskID != nil && strings.TrimSpace(*task.RootTaskID) != "" {
		r := *task.RootTaskID
		rootTaskID = &r
	}
	parentTaskID := task.ID
	forwarded := protocol.DispatchTask{
		ID: makeTaskID(now), BotID: requester.ID, BotName: requester.Name, Prompt: summary, DisplayPrompt: &summary,
		SenderBotID: &senderID, RootTaskID: rootTaskID, ParentTaskID: &parentTaskID, ThreadID: targetThreadID,
		RelayDepth: task.RelayDepth + 1, CreatedAt: protocol.NewTimestamp(now), Status: protocol.TaskStatusQueued,
		FollowUps: []protocol.TaskFollowUp{}, PostReplies: []protocol.TaskReply{}, Steps: []protocol.TaskStep{},
	}
	rec, err := s.PutTask(forwarded)
	if err != nil {
		return err
	}
	e.applyTaskUpsertMemoryLocked(forwarded, rec.Seq)
	s.AfterCommit(func() { e.flushThreadQueueLocked(targetThreadID) })
	return nil
}

// routeCompletedTaskTx 事务内完成任务后的协作板/回传路由：永久不可达照常结单并返回可见提示，仅瞬态失败回滚。
func (e *Engine) routeCompletedTaskTx(s *txSession, task protocol.DispatchTask, replyEventSeq int) (string, error) {
	if err := e.routeCompletedTaskCoreTx(s, task, replyEventSeq); err != nil {
		if !errors.Is(err, ErrRouteUnavailable) {
			return "", err
		}
		return e.recordCompletedRouteUnavailableTx(s, task, replyEventSeq, err)
	}
	return "", nil
}

// recordCompletedRouteUnavailableTx 永久不可达时写可见系统记录、把看板台账行标 dropped 并返回清晰提示。
func (e *Engine) recordCompletedRouteUnavailableTx(s *txSession, task protocol.DispatchTask, replyEventSeq int, routeErr error) (string, error) {
	nowMs := timeNowMs(e)
	boardKey := strings.TrimSpace(ptrValue(task.RootTaskID))
	boardFrozen := false
	if project, ok := e.projectForTaskLocked(task); ok {
		boardKey = project.ID
		boardFrozen = project.Status != protocol.ProjectStatusActive
	}
	targetThreadID := strings.TrimSpace(ptrValue(task.FromThreadID))
	targetName := "上游"
	if task.FromBotID != nil && strings.TrimSpace(*task.FromBotID) != "" {
		targetName = strings.TrimSpace(*task.FromBotID)
		if b, ok := e.findBotLocked(targetName); ok && strings.TrimSpace(b.Name) != "" {
			targetName = b.Name
		}
	} else if targetThreadID != "" {
		if th, _, ok := e.findThreadLocked(targetThreadID); ok && strings.TrimSpace(th.Title) != "" {
			targetName = th.Title
		}
	}
	reason := strings.TrimPrefix(routeErr.Error(), ErrRouteUnavailable.Error()+"：")
	notice := fmt.Sprintf("结论已保存，但「%s」的%s，未回传。", targetName, reason)
	if replyEventSeq > 0 && boardKey != "" && targetThreadID != "" {
		if _, _, ok := e.findThreadLocked(targetThreadID); ok {
			inserted, err := s.InsertBoardDelivery(store.BoardDelivery{
				BoardKey: boardKey, EventSeq: replyEventSeq, TargetThreadID: targetThreadID,
				State: "dropped", CreatedMs: nowMs, UpdatedMs: nowMs,
			})
			if err != nil {
				return "", err
			}
			if !inserted {
				if _, err := s.SetBoardDeliveryState(boardKey, replyEventSeq, targetThreadID,
					[]string{"pending", "enqueued", "delivered"}, "dropped", nil, nowMs); err != nil {
					return "", err
				}
			}
		}
	}
	if boardKey != "" && !boardFrozen {
		if _, _, appendErr := e.appendBoardEntryTx(s, boardKey, store.BoardEntry{
			Timestamp: protocol.NewTimestamp(e.clock().UTC()), Kind: store.BoardEntryKindSystem,
			TaskID: task.ID, ParentTaskID: ptrValue(task.ParentTaskID),
			FromBotID: protocol.BoardUserActorID, FromName: boardSystemSenderName, Text: notice,
			Depth: task.RelayDepth, DedupKey: "route-unavailable:" + task.ID,
		}); appendErr != nil {
			log.Printf("[board] 记录回传不可达系统提示失败 %s：%v", task.ID, appendErr)
		}
	}
	threadID := task.ThreadID
	if strings.TrimSpace(threadID) == "" {
		threadID = task.BotID
	}
	s.AfterCommit(func() { e.toastLocked(notice, threadID) })
	return notice, nil
}

// routeCompletedTaskCoreTx 事务内执行完成后的协作板/回传路由主体。
func (e *Engine) routeCompletedTaskCoreTx(s *txSession, task protocol.DispatchTask, replyEventSeq int) error {
	now := e.clock().UTC()
	if project, ok := e.projectForTaskLocked(task); ok {
		if project.Status != protocol.ProjectStatusActive || task.Reply == nil || task.FromBotID == nil || strings.TrimSpace(*task.FromBotID) == "" {
			return nil
		}
		caller, callerOK := e.findBotLocked(task.BotID)
		requester, requesterOK := e.findBotLocked(strings.TrimSpace(*task.FromBotID))
		if !callerOK || !requesterOK {
			return fmt.Errorf("%w：协作 Bot 不存在", ErrRouteUnavailable)
		}
		if !isBotProjectMember(project, caller) || !isBotProjectMember(project, requester) {
			return fmt.Errorf("%w：协作双方已不是项目成员", ErrRouteUnavailable)
		}
		turnID := task.TurnID
		if turnID == "" {
			turnID = newTurnID(now)
		}
		_, err := e.enqueueBoardWakeTx(s, boardWakeSpec{
			BoardKey: project.ID, Target: requester, TargetThreadID: ptrValue(task.FromThreadID), StrictRoute: true,
			SenderID: caller.ID, ParentTaskID: task.ID, TurnID: turnID, RelayDepth: task.RelayDepth + 1,
			Prompt: task.Reply.Text, CountWake: true,
			DedupKey: fmt.Sprintf("wake:reply:%s:%s", task.ID, requester.ID), EventSeq: replyEventSeq,
		})
		return err
	}
	if task.RootTaskID == nil || strings.TrimSpace(*task.RootTaskID) == "" {
		return e.forwardReplyTx(s, task, true)
	}
	if task.FromBotID == nil || strings.TrimSpace(*task.FromBotID) == "" || task.Reply == nil {
		return nil
	}
	rootID := strings.TrimSpace(*task.RootTaskID)
	caller, ok := e.findBotLocked(task.BotID)
	if !ok {
		return fmt.Errorf("%w：回复方 Bot 不存在", ErrRouteUnavailable)
	}
	state, _, err := s.LoadBoardState(rootID)
	if err != nil {
		return err
	}
	coordinatorID := state.CoordinatorBotID
	if coordinatorID == "" {
		coordinatorID = strings.TrimSpace(*task.FromBotID)
		if _, _, err := s.UpdateBoardState(rootID, func(st *store.BoardState) bool {
			if st.CoordinatorBotID != "" {
				return false
			}
			st.CoordinatorBotID = coordinatorID
			return true
		}); err != nil {
			return err
		}
	}
	coordinatorID = e.boardCoordinatorBotIDLocked(rootID, coordinatorID)
	nextDepth := task.RelayDepth + 1
	mentions := parseBoardMentions(task.Reply.Text, caller, e.bots)
	if len(mentions) > 0 {
		for _, target := range mentions {
			var fromPtr *string
			countWake := true
			if target.ID == coordinatorID {
				fromPtr = nil
				countWake = false
			} else {
				req := caller.ID
				fromPtr = &req
			}
			_, err := e.enqueueBoardWakeTx(s, boardWakeSpec{
				BoardKey: rootID, Target: target, TargetThreadID: "", StrictRoute: false,
				SenderID: caller.ID, FromBotID: fromPtr, ParentTaskID: task.ID, TurnID: task.TurnID,
				RelayDepth: nextDepth, Prompt: task.Reply.Text, CountWake: countWake,
				EventSeq: replyEventSeq,
			})
			if err != nil {
				return err
			}
		}
		return nil
	}
	requester, ok := e.findBotLocked(strings.TrimSpace(*task.FromBotID))
	if !ok {
		return fmt.Errorf("%w：上游 Bot 不存在", ErrRouteUnavailable)
	}
	fromPtr := e.resolveUpstreamRequesterLocked(s, task, requester.ID, coordinatorID)
	countWake := requester.ID != coordinatorID
	_, err = e.enqueueBoardWakeTx(s, boardWakeSpec{
		BoardKey: rootID, Target: requester, TargetThreadID: ptrValue(task.FromThreadID), StrictRoute: true,
		SenderID: caller.ID, FromBotID: fromPtr, ParentTaskID: task.ID, TurnID: task.TurnID,
		RelayDepth: nextDepth, Prompt: task.Reply.Text, CountWake: countWake, EventSeq: replyEventSeq,
	})
	return err
}

// routeFailedOrCancelledTaskTx 事务内处理失败/取消回流；目标不可达时写可见提示并正常完成取消。
func (e *Engine) routeFailedOrCancelledTaskTx(s *txSession, task protocol.DispatchTask, isCancel bool, reason string) error {
	notice := formatBoardFailureNotice(task.BotName, isCancel, reason)
	statusTag := "failed"
	if isCancel {
		statusTag = "cancelled"
	}
	now := e.clock().UTC()
	if project, ok := e.projectForTaskLocked(task); ok {
		if project.Status != protocol.ProjectStatusActive {
			return nil
		}
		// 无上游回流目标的用户任务失败不写孤立的系统条目。
		fromBotID := strings.TrimSpace(ptrValue(task.FromBotID))
		if fromBotID == "" {
			return nil
		}
		body := notice
		failureTurn := failureDedupTurn(task)
		var routeTarget *protocol.Bot
		var routeErr error
		requester, exists := e.findBotLocked(fromBotID)
		if !exists || requester.ID == task.BotID {
			routeErr = fmt.Errorf("%w：上游 Bot 不存在", ErrRouteUnavailable)
		} else if !isBotProjectMember(project, requester) {
			routeErr = fmt.Errorf("%w：上游已不是项目成员", ErrRouteUnavailable)
		} else if _, err := e.resolveBoardWakeTargetTx(project.ID, requester, ptrValue(task.FromThreadID), true); err != nil {
			routeErr = err
		} else {
			routeTarget = &requester
		}
		if routeErr != nil {
			body += fmt.Sprintf("\n（回传目标不可达：%v；已保留系统记录，不回滚本次操作）", routeErr)
			s.AfterCommit(func() { e.toastLocked(body, "") })
		}
		res, _, err := e.appendBoardEntryTx(s, project.ID, store.BoardEntry{
			Kind: store.BoardEntryKindSystem, TurnID: task.TurnID, TaskID: task.ID, ParentTaskID: ptrValue(task.ParentTaskID),
			FromBotID: protocol.BoardUserActorID, FromName: boardSystemSenderName, Text: body, Depth: task.RelayDepth,
			DedupKey: fmt.Sprintf("task-%s:%s:%s", statusTag, task.ID, failureTurn),
		})
		if err != nil {
			return err
		}
		if routeErr != nil {
			return nil
		}
		turnID := task.TurnID
		if turnID == "" {
			turnID = newTurnID(now)
		}
		target := *routeTarget
		_, err = e.enqueueBoardWakeTx(s, boardWakeSpec{
			BoardKey: project.ID, Target: target, TargetThreadID: ptrValue(task.FromThreadID), StrictRoute: true,
			SenderID: task.BotID, ParentTaskID: task.ID, TurnID: turnID, RelayDepth: task.RelayDepth + 1,
			Prompt: notice, CountWake: false, EventSeq: res.Seq,
			DedupKey: fmt.Sprintf("wake:%s:%s:%s:%s", statusTag, task.ID, failureTurn, target.ID),
		})
		if errors.Is(err, ErrRouteUnavailable) {
			s.AfterCommit(func() { e.toastLocked(body, "") })
			return nil
		}
		return err
	}
	rootID := strings.TrimSpace(ptrValue(task.RootTaskID))
	hasRequester := task.FromBotID != nil && strings.TrimSpace(*task.FromBotID) != ""
	if rootID == "" {
		if !hasRequester {
			return nil
		}
		_, ok := e.findBotLocked(strings.TrimSpace(*task.FromBotID))
		if !ok {
			s.AfterCommit(func() { e.toastLocked(notice+"（回传目标不可达：上游 Bot 不存在）", "") })
			return nil
		}
		probe := task
		probe.Reply = &protocol.TaskReply{Text: notice}
		if err := e.forwardReplyTx(s, probe, true); err != nil {
			if errors.Is(err, ErrRouteUnavailable) {
				s.AfterCommit(func() { e.toastLocked(notice+"（回传目标不可达）", "") })
				return nil
			}
			return err
		}
		return nil
	}
	if !hasRequester {
		if _, _, err := e.appendBoardEntryTx(s, rootID, store.BoardEntry{
			Timestamp: protocol.NewTimestamp(now), Kind: store.BoardEntryKindSystem, TaskID: task.ID,
			ParentTaskID: ptrValue(task.ParentTaskID), FromName: boardSystemSenderName, Text: notice,
			Depth: task.RelayDepth, DedupKey: fmt.Sprintf("task-%s:%s:%s", statusTag, task.ID, failureDedupTurn(task)),
		}); err != nil && !isProjectBoardKey(rootID) {
			return err
		}
		return nil
	}
	requester, ok := e.findBotLocked(strings.TrimSpace(*task.FromBotID))
	if !ok {
		s.AfterCommit(func() { e.toastLocked(notice+"（回传目标不可达：上游 Bot 不存在）", "") })
		return nil
	}
	state, _, err := s.LoadBoardState(rootID)
	if err != nil {
		return err
	}
	coordinatorID := state.CoordinatorBotID
	if coordinatorID == "" {
		coordinatorID = strings.TrimSpace(*task.FromBotID)
		if _, _, err := s.UpdateBoardState(rootID, func(st *store.BoardState) bool {
			if st.CoordinatorBotID != "" {
				return false
			}
			st.CoordinatorBotID = coordinatorID
			return true
		}); err != nil {
			return err
		}
	}
	target := requester
	if requester.ID == task.BotID && ptrValue(task.FromThreadID) == task.ThreadID {
		if coord, ok := e.findBotLocked(coordinatorID); ok && coord.ID != task.BotID {
			target = coord
		}
	}
	body := notice
	var routeErr error
	if _, err := e.resolveBoardWakeTargetTx(rootID, target, ptrValue(task.FromThreadID), target.ID == requester.ID); err != nil {
		routeErr = err
		body += fmt.Sprintf("\n（回传目标不可达：%v；已保留系统记录，不回滚本次操作）", err)
		s.AfterCommit(func() { e.toastLocked(body, "") })
	}
	res, _, err := e.appendBoardEntryTx(s, rootID, store.BoardEntry{
		Timestamp: protocol.NewTimestamp(now), Kind: store.BoardEntryKindSystem, TaskID: task.ID,
		ParentTaskID: ptrValue(task.ParentTaskID), FromName: boardSystemSenderName, TargetBotID: target.ID,
		TargetName: target.Name, Text: body, Depth: task.RelayDepth, DedupKey: fmt.Sprintf("task-%s:%s:%s", statusTag, task.ID, failureDedupTurn(task)),
	})
	if err != nil {
		return err
	}
	if routeErr != nil {
		return nil
	}
	fromPtr := e.resolveUpstreamRequesterLocked(s, task, target.ID, coordinatorID)
	_, err = e.enqueueBoardWakeTx(s, boardWakeSpec{
		BoardKey: rootID, Target: target, TargetThreadID: ptrValue(task.FromThreadID), StrictRoute: target.ID == requester.ID,
		SenderID: task.BotID, FromBotID: fromPtr, ParentTaskID: task.ID, TurnID: task.TurnID,
		RelayDepth: task.RelayDepth + 1, Prompt: notice, CountWake: false, EventSeq: res.Seq,
	})
	if errors.Is(err, ErrRouteUnavailable) {
		s.AfterCommit(func() { e.toastLocked(body, "") })
		return nil
	}
	return err
}

// createProjectCircuitBreakSurfaceTx 事务内创建项目熔断阻塞卡片。
func (e *Engine) createProjectCircuitBreakSurfaceTx(s *txSession, project protocol.Project, lead protocol.Bot, threadID, reason string) {
	now := protocol.NewTimestamp(e.clock().UTC())
	title := "项目协作已熔断"
	str, obj := protocol.A2UIString, protocol.A2UIObject
	components := []map[string]protocol.A2UIValue{
		{"id": str("root"), "component": str("Column"), "children": protocol.A2UIArray(str("msg"), str("btn"))},
		{"id": str("msg"), "component": str("Text"), "text": str(reason)},
		{"id": str("btn"), "component": str("Button"), "child": str("btn_text"), "variant": str("primary"),
			"action": obj(map[string]protocol.A2UIValue{"event": obj(map[string]protocol.A2UIValue{"name": str("takeover")})})},
		{"id": str("btn_text"), "component": str("Text"), "text": str("我来接管")},
	}
	generation := 0
	if th, _, ok := e.findThreadLocked(threadID); ok {
		generation = th.Generation
	}
	sf := protocol.BotSurface{
		ID: newSurfaceID(), BotID: lead.ID, ThreadID: threadID, Generation: generation,
		Mode: protocol.SurfaceModeBlocking, Status: protocol.SurfaceStatusActive, Title: &title, Components: components,
		Data: map[string]protocol.A2UIValue{"projectId": str(project.ID), "reason": str(reason)}, CreatedAt: now, UpdatedAt: now,
	}
	if err := s.PutSurface(sf, nil); err != nil {
		log.Printf("[board] 创建项目熔断卡片失败：%v", err)
	}
}

func newSurfaceID() string { return util.NewUUID() }

// forwardBotSupplementTx 事务内把补充回复精确转交给上游 Bot 的 FromThreadID。
func (e *Engine) forwardBotSupplementTx(s *txSession, caller, requester protocol.Bot, origTask protocol.DispatchTask, body string, now time.Time) error {
	targetThreadID := strings.TrimSpace(ptrValue(origTask.FromThreadID))
	project, isProject := e.projectForTaskLocked(origTask)
	boardKey := ptrValue(origTask.RootTaskID)
	if isProject {
		boardKey = project.ID
		if project.Status != protocol.ProjectStatusActive {
			return fmt.Errorf("%w：项目已归档或正在归档", ErrRouteUnavailable)
		}
		callerBot, ok := e.findBotLocked(origTask.BotID)
		if !ok || !isBotProjectMember(project, callerBot) || !isBotProjectMember(project, requester) {
			return fmt.Errorf("%w：协作双方已不是项目成员", ErrRouteUnavailable)
		}
	}
	if targetThreadID == "" {
		return fmt.Errorf("%w：缺少来源会话 FromThreadID", ErrRouteUnavailable)
	}
	th, _, ok := e.findThreadLocked(targetThreadID)
	if !ok {
		return fmt.Errorf("%w：会话 %s 不存在", ErrRouteUnavailable, targetThreadID)
	}
	if th.BotID != requester.ID {
		return fmt.Errorf("%w：会话 %s 不属于「%s」", ErrRouteUnavailable, targetThreadID, requester.Name)
	}
	if !th.IsOpen() {
		return fmt.Errorf("%w：会话 %s 已关闭", ErrRouteUnavailable, targetThreadID)
	}
	if err := e.threadServiceErrLocked(th); err != nil {
		return fmt.Errorf("%w：%v", ErrRouteUnavailable, err)
	}
	if isProject && ptrValue(th.ProjectID) != project.ID {
		return fmt.Errorf("%w：会话 %s 不属于当前项目", ErrRouteUnavailable, targetThreadID)
	}
	senderID := caller.ID
	dp := body
	newTask := protocol.DispatchTask{
		ID: makeTaskID(now), BotID: requester.ID, BotName: requester.Name, Prompt: body, DisplayPrompt: &dp,
		SenderBotID: &senderID, RootTaskID: origTask.RootTaskID, ParentTaskID: &origTask.ID,
		ThreadID: targetThreadID, RelayDepth: origTask.RelayDepth + 1, CreatedAt: protocol.NewTimestamp(now),
		Status: protocol.TaskStatusQueued, FollowUps: []protocol.TaskFollowUp{}, PostReplies: []protocol.TaskReply{}, Steps: []protocol.TaskStep{},
	}
	rec, err := s.PutTask(newTask)
	if err != nil {
		return err
	}
	e.applyTaskUpsertMemoryLocked(newTask, rec.Seq)
	if boardKey != "" {
		entry := store.BoardEntry{
			Timestamp: protocol.NewTimestamp(now), Kind: store.BoardEntryKindReply, TaskID: newTask.ID,
			ParentTaskID: origTask.ID, FromBotID: caller.ID, FromName: caller.Name, TargetBotID: requester.ID,
			TargetName: requester.Name, TargetThreadID: targetThreadID, Text: body, Depth: origTask.RelayDepth,
			DedupKey: "supplement:" + newTask.ID,
		}
		res, _, err := e.appendBoardEntryTx(s, boardKey, entry)
		if err != nil {
			return err
		}
		if res.Seq > 0 {
			nowMs := now.UnixMilli()
			if _, err := s.InsertBoardDelivery(store.BoardDelivery{
				BoardKey: boardKey, EventSeq: res.Seq, TargetThreadID: targetThreadID,
				WakeTaskID: &newTask.ID, State: "enqueued", CreatedMs: nowMs, UpdatedMs: nowMs,
			}); err != nil {
				return err
			}
		}
	}
	s.AfterCommit(func() { e.flushThreadQueueLocked(targetThreadID) })
	return nil
}
