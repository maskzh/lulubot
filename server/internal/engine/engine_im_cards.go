package engine

import (
	"context"
	"fmt"
	"reflect"
	"strings"

	"github.com/maskzh/lulubot/server/internal/im"
	"github.com/maskzh/lulubot/server/internal/protocol"
)

// syncSurfacesToIMLocked 监听 surfaces 变更，向 IM 渠道发送新卡片或原地 PATCH 更新已有卡片。
func (e *Engine) syncSurfacesToIMLocked(currentSurfaces []protocol.BotSurface, isInitialLoad bool) {
	if e.imManager == nil {
		return
	}
	for _, sf := range currentSurfaces {
		if sf.IMSource == nil {
			continue
		}
		source := *sf.IMSource
		if sf.IMMessageID != nil && *sf.IMMessageID != "" {
			if isInitialLoad {
				e.surfaceSync.syncedIMUpdated[sf.ID] = sf.UpdatedAt.Time
				continue
			}
			if last, ok := e.surfaceSync.syncedIMUpdated[sf.ID]; ok && !sf.UpdatedAt.Time.After(last) {
				continue
			}
			e.surfaceSync.syncedIMUpdated[sf.ID] = sf.UpdatedAt.Time
			e.patchSurfaceToIMAsync(sf, source, *sf.IMMessageID)
			continue
		}
		if sf.Status == protocol.SurfaceStatusActive {
			if _, sending := e.surfaceSync.sendingIMIDs[sf.ID]; sending {
				continue
			}
			e.surfaceSync.sendingIMIDs[sf.ID] = struct{}{}
			e.sendNewSurfaceToIMAsync(sf, source)
		}
	}
}

func (e *Engine) sendNewSurfaceToIMAsync(surface protocol.BotSurface, source protocol.IMMessageSource) {
	snapshotUpdatedAt := surface.UpdatedAt.Time
	e.spawn(func(ctx context.Context) {
		messageID, err := e.imManager.SendCard(ctx, surface.BotID, source, surface)
		if err != nil {
			name := imChannelDisplayName(source.ChannelKind)
			e.doAsync(func() {
				delete(e.surfaceSync.sendingIMIDs, surface.ID)
				e.toastLocked(fmt.Sprintf("发送%s卡片失败：%v", name, err), "")
			})
			return
		}
		updated, ok := e.mutateSurface(surface.ID, func(cur *protocol.BotSurface) {
			mid := messageID
			cur.IMMessageID = &mid
		})
		e.doAsync(func() {
			delete(e.surfaceSync.sendingIMIDs, surface.ID)
			if !ok {
				return
			}
			e.surfaceSync.syncedIMUpdated[updated.ID] = updated.UpdatedAt.Time
			e.reloadSurfacesLocked(true)
			needsPatch := (updated.UpdatedAt.Time.After(snapshotUpdatedAt) &&
				(updated.Status != surface.Status ||
					!reflect.DeepEqual(updated.Components, surface.Components) ||
					!reflect.DeepEqual(updated.Data, surface.Data))) ||
				!equalStrPtr(updated.IMReplyText, surface.IMReplyText)
			if needsPatch {
				e.patchSurfaceToIMAsync(updated, source, messageID)
			}
		})
	})
}

func (e *Engine) patchSurfaceToIMAsync(surface protocol.BotSurface, source protocol.IMMessageSource, messageID string) {
	e.spawn(func(ctx context.Context) {
		if err := e.imManager.UpdateCard(ctx, surface.BotID, source.ChannelID, messageID, surface); err != nil {
			name := imChannelDisplayName(source.ChannelKind)
			e.doAsync(func() {
				e.toastLocked(fmt.Sprintf("更新%s卡片失败：%v", name, err), "")
			})
		}
	})
}

// handleIncomingIMCardAction 处理飞书等 IM 平台的交互卡片回调，在 ACK 预算内完成落盘与双端联动。
func (e *Engine) handleIncomingIMCardAction(_ context.Context, botID string, event im.CardActionEvent) *im.CardActionResponse {
	var (
		response         *im.CardActionResponse
		callbackThread   protocol.Thread
		callbackBot      protocol.Bot
		record           protocol.SurfaceActionRecord
		updatedSurface   protocol.BotSurface
		dispatchCallback bool
	)
	if !e.doSync(func() {
		var target *protocol.BotSurface
		for _, sf := range e.surfaces {
			if sf.ID == event.SurfaceID && sf.BotID == botID {
				cp := cloneSurfaceSnapshot(sf)
				target = &cp
				break
			}
		}
		if target == nil {
			response = &im.CardActionResponse{ToastType: "warning", ToastContent: "卡片已失效"}
			return
		}
		if target.IMSource != nil {
			if event.ChannelID != "" && target.IMSource.ChannelID != event.ChannelID {
				response = &im.CardActionResponse{ToastType: "warning", ToastContent: "卡片来源渠道不匹配"}
				return
			}
			if event.ChatID != "" && target.IMSource.ChatID != event.ChatID {
				response = &im.CardActionResponse{ToastType: "warning", ToastContent: "卡片来源会话不匹配"}
				return
			}
		}
		if target.IMMessageID != nil && *target.IMMessageID != "" && event.MessageID != "" && *target.IMMessageID != event.MessageID {
			response = &im.CardActionResponse{ToastType: "warning", ToastContent: "卡片消息已过期"}
			return
		}
		if target.Status != protocol.SurfaceStatusActive {
			notice := "该卡片已取消"
			if target.Status == protocol.SurfaceStatusResolved {
				notice = "该卡片已提交"
			}
			response = &im.CardActionResponse{ToastType: "info", ToastContent: notice, UpdatedSurface: target}
			return
		}
		var valid bool
		callbackThread, valid = e.surfaceCallbackThreadLocked(*target)
		if valid {
			callbackBot, valid = e.findBotLocked(target.BotID)
		}
		if !valid {
			response = &im.CardActionResponse{ToastType: "warning", ToastContent: "卡片已失效"}
			return
		}
		mergedData := mergeIMFormData(event.FormData, target.Data, target.Components)
		recordData := mergedData
		if recordData == nil {
			recordData = event.FormData
		}
		now := protocol.NewTimestamp(e.clock().UTC())
		record = protocol.SurfaceActionRecord{
			Name:      event.ActionName,
			Context:   event.Context,
			Data:      recordData,
			Timestamp: now,
		}
		var alreadyResolved *protocol.BotSurface
		applied := false
		if err := e.commitLocked(func(s *txSession) error {
			for i := range e.surfaces {
				if e.surfaces[i].ID != target.ID {
					continue
				}
				cur := cloneSurfaceSnapshot(e.surfaces[i])
				if cur.Status != protocol.SurfaceStatusActive {
					cp := cur
					alreadyResolved = &cp
					return nil
				}
				cur.LastAction = &record
				if mergedData != nil {
					cur.Data = mergedData
				}
				if cur.IMMessageID == nil && event.MessageID != "" {
					mid := event.MessageID
					cur.IMMessageID = &mid
				}
				if cur.Mode == protocol.SurfaceModeBlocking {
					cur.Status = protocol.SurfaceStatusResolved
				}
				cur.UpdatedAt = now
				if err := s.PutSurface(cur, nil); err != nil {
					return err
				}
				updatedSurface = cur
				applied = true
				s.AfterCommit(func() { e.notifySurfaceWaiter(cur.ID) })
				return nil
			}
			return nil
		}); err != nil {
			response = &im.CardActionResponse{ToastType: "warning", ToastContent: "卡片已失效"}
			return
		}
		if !applied {
			notice := "该卡片已取消"
			if alreadyResolved != nil && alreadyResolved.Status == protocol.SurfaceStatusResolved {
				notice = "该卡片已提交"
			}
			response = &im.CardActionResponse{ToastType: "info", ToastContent: notice, UpdatedSurface: alreadyResolved}
			return
		}
		e.surfaceSync.syncedIMUpdated[updatedSurface.ID] = updatedSurface.UpdatedAt.Time
		e.broadcastLocked(protocol.EventClearNotifications, protocol.ClearNotificationsEventData{BotID: updatedSurface.BotID})
		if updatedSurface.Mode == protocol.SurfaceModeBlocking {
			cp := updatedSurface
			response = &im.CardActionResponse{
				ToastType:      "success",
				ToastContent:   fmt.Sprintf("已提交（%s）", event.ActionName),
				UpdatedSurface: &cp,
			}
			return
		}
		if callbackBot.ID != "" {
			dispatchCallback = true
		}
		response = &im.CardActionResponse{ToastType: "info", ToastContent: "已收到，处理中"}
	}) {
		return &im.CardActionResponse{ToastType: "warning", ToastContent: "卡片已失效"}
	}
	if dispatchCallback {
		callbackSource := updatedSurface.IMSource
		if callbackSource == nil {
			src := protocol.IMMessageSource{
				ChannelID:   event.ChannelID,
				ChannelKind: event.ChannelKind,
				ChatID:      event.ChatID,
				MessageID:   event.MessageID,
				ChatType:    im.ChatTypeDirect,
			}
			callbackSource = &src
		}
		e.dispatchInteractiveSurfaceCallbackWithIMSource(updatedSurface, record, callbackBot, callbackThread, callbackSource)
	}
	if response == nil {
		response = &im.CardActionResponse{ToastType: "warning", ToastContent: "卡片已失效"}
	}
	return response
}

func findIMReplyCard(task protocol.DispatchTask, surfaces []protocol.BotSurface) (protocol.BotSurface, bool) {
	if task.IMSource == nil || task.Reply == nil || len(task.Reply.SurfaceIDs) == 0 {
		return protocol.BotSurface{}, false
	}
	byID := make(map[string]protocol.BotSurface, len(surfaces))
	for _, sf := range surfaces {
		byID[sf.ID] = sf
	}
	for i := len(task.Reply.SurfaceIDs) - 1; i >= 0; i-- {
		sf, ok := byID[task.Reply.SurfaceIDs[i]]
		if ok && sf.IMSource != nil &&
			sf.IMSource.ChannelID == task.IMSource.ChannelID &&
			sf.IMSource.ChatID == task.IMSource.ChatID {
			return sf, true
		}
	}
	return protocol.BotSurface{}, false
}

func mergeIMFormData(
	incoming map[string]protocol.A2UIValue,
	existing map[string]protocol.A2UIValue,
	components []map[string]protocol.A2UIValue,
) map[string]protocol.A2UIValue {
	if len(incoming) == 0 {
		return existing
	}
	choicePaths := make(map[string]struct{})
	for _, comp := range components {
		kindVal, ok := comp["component"]
		if !ok || kindVal.Kind != protocol.A2UIKindString || kindVal.Str != "ChoicePicker" {
			continue
		}
		valObj, ok := comp["value"]
		if !ok || valObj.Kind != protocol.A2UIKindObject {
			continue
		}
		pathVal, ok := valObj.Object["@path"]
		if !ok || pathVal.Kind != protocol.A2UIKindString {
			continue
		}
		trimmed := strings.Trim(pathVal.Str, "/")
		if trimmed != "" {
			choicePaths[trimmed] = struct{}{}
		}
	}
	merged := make(map[string]protocol.A2UIValue, len(existing)+len(incoming))
	for k, v := range existing {
		merged[k] = v
	}
	deepMergeIMForm(incoming, merged, "", choicePaths)
	return merged
}

func deepMergeIMForm(
	src map[string]protocol.A2UIValue,
	dst map[string]protocol.A2UIValue,
	prefix string,
	choicePaths map[string]struct{},
) {
	for k, v := range src {
		fullPath := k
		if prefix != "" {
			fullPath = prefix + "/" + k
		}
		if v.Kind == protocol.A2UIKindObject {
			if cur, exists := dst[k]; exists && cur.Kind == protocol.A2UIKindObject {
				next := make(map[string]protocol.A2UIValue, len(cur.Object)+len(v.Object))
				for ck, cv := range cur.Object {
					next[ck] = cv
				}
				deepMergeIMForm(v.Object, next, fullPath, choicePaths)
				dst[k] = protocol.A2UIObject(next)
				continue
			}
		}
		if _, isChoice := choicePaths[fullPath]; isChoice && v.Kind == protocol.A2UIKindString {
			dst[k] = protocol.A2UIValue{
				Kind:  protocol.A2UIKindArray,
				Array: []protocol.A2UIValue{protocol.A2UIString(v.Str)},
			}
			continue
		}
		dst[k] = v
	}
}
