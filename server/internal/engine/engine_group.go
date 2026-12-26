package engine

import (
	"context"
	"fmt"
	"log"

	"github.com/maskzh/lulubot/server/internal/adapter"
	"github.com/maskzh/lulubot/server/internal/group"
	"github.com/maskzh/lulubot/server/internal/protocol"
)

func (e *Engine) createGroup(name string, memberIDs []string) (protocol.BotGroup, error) {
	grp, err := e.groupSvc.CreateGroup(name, memberIDs)
	if err != nil {
		return protocol.BotGroup{}, err
	}
	e.doSync(func() {
		e.reloadGroupsLocked(true)
		e.initializeReadCursorLocked(grp.ID, e.clock().UTC())
	})
	return grp, nil
}

func (e *Engine) deleteGroup(grp protocol.BotGroup) {
	e.doSync(func() {
		var matched *protocol.BotGroup
		for _, latest := range e.groups {
			if latest.ID == grp.ID {
				cp := latest
				matched = &cp
				break
			}
		}
		if matched == nil {
			return
		}
		for _, tk := range e.tasks {
			if tk.GroupID != nil && *tk.GroupID == matched.ID && protocol.IsPendingTaskStatus(tk.Status) {
				e.cancelTaskLocked(tk)
			}
		}
		for _, memberID := range matched.MemberIDs {
			if bot, ok := e.findBotLocked(memberID); ok {
				e.stopGroupSessionsLocked(bot, func(gid string) bool { return gid == matched.ID })
			}
		}
		if err := e.store.DeleteGroup(matched.ID); err != nil {
			return
		}
		if _, ok := e.readCursors[matched.ID]; ok {
			delete(e.readCursors, matched.ID)
			e.broadcastReadCursorsLocked()
		}
		e.reloadTasksLocked(true)
		e.reloadGroupsLocked(true)
	})
}

func (e *Engine) renameGroup(grp protocol.BotGroup, name string) {
	if _, err := e.groupSvc.RenameGroup(grp.ID, name); err != nil {
		return
	}
	e.doSync(func() {
		e.reloadGroupsLocked(true)
	})
}

func (e *Engine) removeMember(bot protocol.Bot, grp protocol.BotGroup) {
	_, removed, err := e.groupSvc.RemoveMember(grp.ID, bot.ID)
	if err != nil || !removed {
		return
	}
	e.doSync(func() {
		e.stopGroupSessionsLocked(bot, func(gid string) bool { return gid == grp.ID })
		e.reloadGroupsLocked(true)
	})
}

func (e *Engine) stopGroupSessionsLocked(bot protocol.Bot, matches func(groupID string) bool) {
	type groupStopTarget struct {
		session protocol.Bot
		groupID string
	}
	var targets []groupStopTarget
	for _, grp := range e.groups {
		if !matches(grp.ID) {
			continue
		}
		sess := group.GroupSession(bot, grp.ID, false)
		targets = append(targets, groupStopTarget{session: sess, groupID: grp.ID})
	}
	if len(targets) == 0 {
		return
	}
	if !e.runtimeAvailable() {
		for _, t := range targets {
			name := t.session.HerdrSessionName
			if !e.sessionMappingExists(name) {
				continue
			}
			// 运行时不可用时保留映射并登记待清理，待恢复后确认停止再删除映射（当前已持有主循环锁）
			e.recordUnavailableTerminalCleanupLocked(name, pendingTerminalCleanup{
				ForgetConversation: true,
				OwnerBotID:         bot.ID,
				ExpectedSessionID:  adapter.EffectiveSessionID(t.session),
				GroupID:            t.groupID,
			})
		}
		return
	}
	e.spawn(func(ctx context.Context) {
		for _, t := range targets {
			name := t.session.HerdrSessionName
			cleanup := pendingTerminalCleanup{
				ForgetConversation: true,
				OwnerBotID:         bot.ID,
				ExpectedSessionID:  adapter.EffectiveSessionID(t.session),
				GroupID:            t.groupID,
			}
			lock := e.terminalOpMutex(name)
			lock.Lock()
			stopErr := e.runtime.StopTerminal(ctx, name)
			if stopErr != nil {
				log.Printf("[group] 停止群会话终端 %s 失败，保留会话映射待重试：%v", name, stopErr)
				e.recordFailedTerminalCleanup(ctx, name, cleanup)
				lock.Unlock()
				continue
			}
			e.clearPendingTerminalCleanup(name)
			_ = e.store.RemoveAgentSessions(func(n string) bool { return n == name })
			lock.Unlock()
		}
	})
}

func (e *Engine) postGroupMessage(groupID, prompt string, segments []protocol.MessageSegment, attachments *protocol.MessageAttachments) error {
	e.doSync(func() {
		e.markConversationReadToLatestLocked(groupID)
	})
	if _, _, err := e.groupSvc.PostUserMessage(groupID, prompt, segments, attachments); err != nil {
		return err
	}
	e.doSync(func() {
		e.reloadTasksLocked(true)
		e.reloadGroupsLocked(true)
		e.deliverGroupMessagesLocked(groupID)
	})
	return nil
}

func (e *Engine) deliverGroupMessagesLocked(groupID string) {
	deliveries, err := e.groupSvc.PrepareDeliveries(groupID)
	if err != nil {
		e.toastLocked(fmt.Sprintf("群聊投递失败：%v", err), groupID)
		return
	}
	hasFollowUp := false
	for _, d := range deliveries {
		if d.Kind == group.DeliveryKindFollowUp {
			hasFollowUp = true
			break
		}
	}
	if hasFollowUp {
		e.reloadTasksLocked(true)
	}
	e.reloadGroupsLocked(true)
	for _, d := range deliveries {
		switch d.Kind {
		case group.DeliveryKindTask:
			e.deliverTaskLocked(d.Task, d.Bot)
		case group.DeliveryKindFollowUp:
			if d.FollowUp != nil {
				e.deliverFollowUpLocked(*d.FollowUp, d.Task, d.Bot)
			}
		}
	}
}

func (e *Engine) finishGroupTaskLocked(task protocol.DispatchTask) {
	if task.GroupID == nil || *task.GroupID == "" {
		return
	}
	groupID := *task.GroupID
	_, _ = e.groupSvc.RecordCompletion(task)
	e.reloadGroupsLocked(true)
	e.deliverGroupMessagesLocked(groupID)
}
