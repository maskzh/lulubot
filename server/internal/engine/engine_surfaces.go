package engine

import (
	"encoding/json"
	"fmt"
	"strings"

	"github.com/maskzh/lulubot/server/internal/envelope"
	"github.com/maskzh/lulubot/server/internal/protocol"
)

// mutateSurface 在单写者主循环事务内原子读取、修改并保存指定卡片。
func (e *Engine) mutateSurface(surfaceID string, mutate func(sf *protocol.BotSurface)) (protocol.BotSurface, bool) {
	var (
		updated protocol.BotSurface
		ok      bool
	)
	if runErr := e.commitOnLoop(func(s *txSession) error {
		surfaces, err := s.LoadSurfaces()
		if err != nil {
			return err
		}
		for i := range surfaces {
			if surfaces[i].ID != surfaceID {
				continue
			}
			sf := cloneSurfaceSnapshot(surfaces[i])
			mutate(&sf)
			if err := s.PutSurface(sf, nil); err != nil {
				return err
			}
			updated, ok = sf, true
			return nil
		}
		return nil
	}); runErr != nil {
		return protocol.BotSurface{}, false
	}
	return updated, ok
}

// mutateSurfaceValidated 在主循环事务内同时核对请求参数、当前卡片及所属会话代次，通过后才写盘。
func (e *Engine) mutateSurfaceValidated(request protocol.BotSurface, mutate func(sf *protocol.BotSurface)) (updated protocol.BotSurface, thread protocol.Thread, bot protocol.Bot, ok bool, found bool) {
	if !e.doSync(func() {
		if txErr := e.commitLocked(func(s *txSession) error {
			surfaces, loadErr := s.LoadSurfaces()
			if loadErr != nil {
				return loadErr
			}
			for i := range surfaces {
				cur := cloneSurfaceSnapshot(surfaces[i])
				if cur.ID != request.ID {
					continue
				}
				found = true
				if request.BotID != "" && request.BotID != cur.BotID {
					return nil
				}
				if request.ThreadID != "" && request.ThreadID != e.surfaceThreadID(cur) {
					return nil
				}
				if request.Generation != 0 && request.Generation != cur.Generation {
					return nil
				}
				th, valid := e.surfaceCallbackThreadLocked(cur)
				if !valid {
					return nil
				}
				b, exists := e.findBotLocked(cur.BotID)
				if !exists {
					return nil
				}
				mutate(&cur)
				if err := s.PutSurface(cur, nil); err != nil {
					return err
				}
				updated, thread, bot, ok = cur, th, b, true
				return nil
			}
			return nil
		}); txErr != nil {
			return
		}
	}) {
		return
	}
	return
}

func (e *Engine) registerBlockingSurfaceWaiter(surfaceID string) chan struct{} {
	return e.surfaceWaiters.register(surfaceID)
}

func (e *Engine) unregisterBlockingSurfaceWaiter(surfaceID string, ch chan struct{}) {
	e.surfaceWaiters.unregister(surfaceID, ch)
}

func (e *Engine) notifySurfaceWaiter(surfaceID string) {
	e.surfaceWaiters.wake(surfaceID)
}

func (e *Engine) wakeAllBlockingSurfaceWaiters() {
	e.surfaceWaiters.wakeAll()
}

func (e *Engine) normalizeStaleBlockingSurfacesTx(s *txSession) error {
	pendingTaskIDs := make(map[string]struct{})
	pendingBotIDs := make(map[string]struct{})
	knownTaskIDs := make(map[string]struct{}, len(e.tasks))
	for _, tk := range e.tasks {
		knownTaskIDs[tk.ID] = struct{}{}
		if protocol.IsPendingTaskStatus(tk.Status) {
			pendingTaskIDs[tk.ID] = struct{}{}
			pendingBotIDs[tk.BotID] = struct{}{}
		}
	}
	_, err := e.dismissActiveBlockingSurfacesTx(s, func(sf protocol.BotSurface) bool {
		if sf.TaskID != nil {
			id := *sf.TaskID
			if _, known := knownTaskIDs[id]; !known {
				if rec, found, getErr := s.GetTask(id); getErr == nil && found {
					knownTaskIDs[id] = struct{}{}
					if protocol.IsPendingTaskStatus(rec.Task.Status) {
						pendingTaskIDs[id] = struct{}{}
					}
				}
			}
			if _, known := knownTaskIDs[id]; known {
				_, pending := pendingTaskIDs[id]
				return !pending
			}
		}
		_, botPending := pendingBotIDs[sf.BotID]
		return !botPending
	})
	return err
}

func (e *Engine) dismissActiveBlockingSurfacesLocked(predicate func(protocol.BotSurface) bool) {
	if s := e.activeTxOnLoop(); s != nil {
		_, _ = e.dismissActiveBlockingSurfacesTx(s, predicate)
		return
	}
	_ = e.commitOnLoop(func(s *txSession) error {
		_, err := e.dismissActiveBlockingSurfacesTx(s, predicate)
		return err
	})
}

func (e *Engine) dismissActiveBlockingSurfacesTx(s *txSession, predicate func(protocol.BotSurface) bool) (bool, error) {
	changed, dismissed, err := s.DismissActiveBlockingSurfaces(predicate)
	if err != nil || !changed {
		return changed, err
	}
	s.AfterCommit(func() {
		for _, sf := range dismissed {
			e.notifySurfaceWaiter(sf.ID)
		}
	})
	return true, nil
}

func (e *Engine) dismissActiveBlockingSurfacesForEndedTaskLocked(task protocol.DispatchTask) {
	hasOtherPending := false
	for _, tk := range e.tasks {
		if tk.BotID == task.BotID && protocol.IsPendingTaskStatus(tk.Status) {
			hasOtherPending = true
			break
		}
	}
	e.dismissActiveBlockingSurfacesLocked(func(sf protocol.BotSurface) bool {
		if sf.TaskID != nil && *sf.TaskID == task.ID {
			return true
		}
		return !hasOtherPending && sf.TaskID == nil && sf.BotID == task.BotID
	})
}

// --- 交互卡片提交与关闭 ---

func (e *Engine) submitSurfaceAction(
	surface protocol.BotSurface,
	actionName string,
	actionCtx map[string]protocol.A2UIValue,
	data map[string]protocol.A2UIValue,
) {
	now := protocol.NewTimestamp(e.clock().UTC())
	record := protocol.SurfaceActionRecord{
		Name:      actionName,
		Context:   actionCtx,
		Data:      data,
		Timestamp: now,
	}
	updated, callbackThread, callbackBot, ok, found := e.mutateSurfaceValidated(surface, func(cur *protocol.BotSurface) {
		cur.LastAction = &record
		if data != nil {
			cur.Data = data
		}
		if cur.Mode == protocol.SurfaceModeBlocking {
			cur.Status = protocol.SurfaceStatusResolved
		}
		cur.UpdatedAt = now
	})
	if !ok {
		if !found {
			e.doSync(func() {
				e.toastLocked("提交失败：未找到目标卡片", surface.BotID)
			})
		}
		return
	}

	e.notifySurfaceWaiter(updated.ID)

	if !e.doSync(func() {
		e.reloadSurfacesLocked(true)
		e.markConversationReadToLatestLocked(e.surfaceThreadID(updated))
		e.broadcastLocked(protocol.EventClearNotifications, protocol.ClearNotificationsEventData{BotID: updated.BotID})
	}) {
		return
	}

	if updated.Mode == protocol.SurfaceModeInteractive && callbackBot.ID != "" {
		e.dispatchInteractiveSurfaceCallback(updated, record, callbackBot, callbackThread)
	}
}

func (e *Engine) dismissSurface(surface protocol.BotSurface) {
	now := protocol.NewTimestamp(e.clock().UTC())
	updated, _, _, ok, _ := e.mutateSurfaceValidated(surface, func(cur *protocol.BotSurface) {
		cur.Status = protocol.SurfaceStatusDismissed
		cur.UpdatedAt = now
	})
	if !ok {
		return
	}
	e.notifySurfaceWaiter(updated.ID)
	e.doSync(func() {
		e.reloadSurfacesLocked(true)
		e.markConversationReadToLatestLocked(e.surfaceThreadID(updated))
		e.broadcastLocked(protocol.EventClearNotifications, protocol.ClearNotificationsEventData{BotID: updated.BotID})
	})
}

// surfaceThreadID 返回卡片所属会话 ID（兼容旧卡片缺省为 Bot 主会话）。
func (e *Engine) surfaceThreadID(surface protocol.BotSurface) string {
	if surface.ThreadID != "" {
		return surface.ThreadID
	}
	return surface.BotID
}

// surfaceCallbackThreadLocked 校验卡片回调所属会话与代次，仅当前开放且代次一致的卡片允许回调。
func (e *Engine) surfaceCallbackThreadLocked(surface protocol.BotSurface) (protocol.Thread, bool) {
	th, _, ok := e.findThreadLocked(e.surfaceThreadID(surface))
	if !ok || !th.IsOpen() || th.BotID != surface.BotID {
		return protocol.Thread{}, false
	}
	if surface.Generation != 0 && th.Generation != surface.Generation {
		return protocol.Thread{}, false
	}
	return th, true
}

func (e *Engine) dispatchInteractiveSurfaceCallback(surface protocol.BotSurface, record protocol.SurfaceActionRecord, bot protocol.Bot, thread protocol.Thread) {
	e.dispatchInteractiveSurfaceCallbackWithIMSource(surface, record, bot, thread, surface.IMSource)
}

func (e *Engine) dispatchInteractiveSurfaceCallbackWithIMSource(
	surface protocol.BotSurface,
	record protocol.SurfaceActionRecord,
	bot protocol.Bot,
	thread protocol.Thread,
	imSource *protocol.IMMessageSource,
) {
	payload := map[string]protocol.A2UIValue{
		"surface_id": {Kind: protocol.A2UIKindString, Str: surface.ID},
		"action":     {Kind: protocol.A2UIKindString, Str: record.Name},
	}
	if record.Context != nil {
		payload["context"] = protocol.A2UIValue{Kind: protocol.A2UIKindObject, Object: record.Context}
	}
	if record.Data != nil {
		payload["data"] = protocol.A2UIValue{Kind: protocol.A2UIKindObject, Object: record.Data}
	}
	rawJSON, err := json.Marshal(payload)
	if err != nil {
		rawJSON = []byte("{}")
	}
	prompt := envelope.FormatElement("action", []envelope.Attr{
		envelope.AttrString("surface_id", surface.ID),
		envelope.AttrString("name", record.Name),
	}, string(rawJSON))
	cardTitle := surface.ID
	if surface.Title != nil && strings.TrimSpace(*surface.Title) != "" {
		cardTitle = *surface.Title
	}
	displayPrompt := fmt.Sprintf("卡片操作：%s · %s", cardTitle, record.Name)
	now := e.clock().UTC()
	task := protocol.DispatchTask{
		ID:            makeTaskID(now),
		BotID:         bot.ID,
		BotName:       bot.Name,
		ThreadID:      thread.ID,
		Prompt:        prompt,
		DisplayPrompt: &displayPrompt,
		IMSource:      imSource,
		CreatedAt:     protocol.NewTimestamp(now),
		Status:        protocol.TaskStatusQueued,
		IsSystemEvent: true,
		FollowUps:     []protocol.TaskFollowUp{},
		PostReplies:   []protocol.TaskReply{},
		Steps:         []protocol.TaskStep{},
	}
	if err := e.submitNewTask(task, bot, nil); err != nil {
		e.doSync(func() {
			e.toastLocked(fmt.Sprintf("卡片回调投递失败：%v", err), bot.ID)
		})
	}
}
