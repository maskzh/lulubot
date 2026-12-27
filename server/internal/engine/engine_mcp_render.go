package engine

import (
	"context"
	"encoding/json"
	"fmt"
	"slices"
	"strings"
	"time"

	"github.com/maskzh/lulubot/server/internal/mcp"
	"github.com/maskzh/lulubot/server/internal/memory"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/util"
)

// memoryBackendAdapter 将 memory.Client 适配为 mcp.MemoryBackend（项目权限由 memory.Client 命名空间级回调兜底）。
type memoryBackendAdapter struct {
	client *memory.Client
	// defaultProjectNamespace 当前话题所属项目的记忆命名空间，用于默认搜索附带本项目范围。
	defaultProjectNamespace string
}

func (a *memoryBackendAdapter) Search(ctx context.Context, caller protocol.Bot, query string, namespace *string, limit int) ([]mcp.MemoryRecord, error) {
	ns := ""
	if namespace != nil {
		ns = *namespace
	}
	var (
		records []memory.Record
		err     error
	)
	if ns == "" {
		records, err = a.client.SearchWithDefaultScopes(ctx, caller, query, a.defaultProjectNamespace, limit)
	} else {
		records, err = a.client.Search(ctx, caller, query, ns, limit)
	}
	if err != nil {
		return nil, err
	}
	return convertMemoryRecords(records), nil
}

func (a *memoryBackendAdapter) List(ctx context.Context, caller protocol.Bot, namespace *string, limit int) ([]mcp.MemoryRecord, error) {
	ns := ""
	if namespace != nil {
		ns = *namespace
	}
	records, err := a.client.List(ctx, caller, ns, limit)
	if err != nil {
		return nil, err
	}
	return convertMemoryRecords(records), nil
}

func (a *memoryBackendAdapter) Save(ctx context.Context, caller protocol.Bot, title, content string, tags []string, namespace *string) (mcp.MemoryRecord, error) {
	ns := ""
	if namespace != nil {
		ns = *namespace
	}
	rec, err := a.client.Save(ctx, caller, title, content, tags, ns)
	if err != nil {
		return mcp.MemoryRecord{}, err
	}
	return convertMemoryRecord(rec), nil
}

func (a *memoryBackendAdapter) Update(ctx context.Context, caller protocol.Bot, id string, title, content *string, tags []string) (mcp.MemoryRecord, error) {
	var tagsPtr *[]string
	if tags != nil {
		cp := append([]string(nil), tags...)
		tagsPtr = &cp
	}
	rec, err := a.client.Update(ctx, caller, id, title, content, tagsPtr)
	if err != nil {
		return mcp.MemoryRecord{}, err
	}
	return convertMemoryRecord(rec), nil
}

func (a *memoryBackendAdapter) Delete(ctx context.Context, caller protocol.Bot, id string) error {
	return a.client.Delete(ctx, caller, id)
}

func convertMemoryRecord(r memory.Record) mcp.MemoryRecord {
	return mcp.MemoryRecord{
		ID:        r.ID,
		Namespace: r.Namespace,
		Title:     r.Title,
		Content:   r.Content,
		Tags:      r.Tags,
		UpdatedAt: r.UpdatedAt,
	}
}

func convertMemoryRecords(src []memory.Record) []mcp.MemoryRecord {
	out := make([]mcp.MemoryRecord, len(src))
	for i, r := range src {
		out[i] = convertMemoryRecord(r)
	}
	return out
}

// RenderCard 渲染或原地更新 A2UI 卡片：interactive 立即返回；blocking 阻塞等待 submitSurfaceAction / dismissSurface / 超时。
func (b *engineMCPBackend) RenderCard(ctx context.Context, caller mcp.Caller, params mcp.RenderCardParams) (string, error) {
	if err := b.validateCaller(caller); err != nil {
		return "", err
	}
	surfaceID := util.NewUUID()
	if params.SurfaceID != nil && strings.TrimSpace(*params.SurfaceID) != "" {
		surfaceID = strings.TrimSpace(*params.SurfaceID)
	}

	var resolvedTaskID *string
	var linkedTask *protocol.DispatchTask
	if params.TaskID != nil && strings.TrimSpace(*params.TaskID) != "" {
		tid := strings.TrimSpace(*params.TaskID)
		for _, tk := range b.eng.store.LoadTasks() {
			if tk.ID == tid {
				cp := tk
				linkedTask = &cp
				break
			}
		}
		if linkedTask == nil {
			return "", mcp.ToolError{Message: fmt.Sprintf("没有找到任务 %s", tid)}
		}
		if linkedTask.BotID != caller.Bot.ID || (caller.ThreadID != "" && linkedTask.ThreadID != caller.ThreadID) {
			return "", mcp.ToolError{Message: fmt.Sprintf("任务 %s 不属于当前话题", tid)}
		}
		resolvedTaskID = &tid
	} else {
		for _, tk := range b.eng.store.LoadTasks() {
			if tk.BotID == caller.Bot.ID && tk.ThreadID == caller.ThreadID && tk.Status == protocol.TaskStatusRunning && tk.IMSource != nil {
				if linkedTask == nil || tk.CreatedAt.After(linkedTask.CreatedAt.Time) {
					cp := tk
					linkedTask = &cp
				}
			}
		}
		if linkedTask != nil {
			tid := linkedTask.ID
			resolvedTaskID = &tid
		}
	}

	nowTS := protocol.NewTimestamp(b.eng.clock().UTC())
	mode := params.Mode
	if mode == "" {
		mode = protocol.SurfaceModeInteractive
	}

	var waiterCh chan struct{}
	if mode == protocol.SurfaceModeBlocking {
		// 先注册唤醒通道再落盘，避免刚落盘即提交造成的唤醒竞态
		waiterCh = b.eng.registerBlockingSurfaceWaiter(surfaceID)
		defer b.eng.unregisterBlockingSurfaceWaiter(surfaceID, waiterCh)
	}

	b.eng.surfaceStoreMu.Lock()
	var existing *protocol.BotSurface
	for _, sf := range b.eng.store.LoadSurfaces() {
		if sf.ID == surfaceID {
			cp := sf
			existing = &cp
			break
		}
	}
	var surface protocol.BotSurface
	if existing != nil {
		existingThreadID := b.eng.surfaceThreadID(*existing)
		if existing.BotID != caller.Bot.ID || existingThreadID != caller.ThreadID {
			b.eng.surfaceStoreMu.Unlock()
			return "", mcp.ToolError{Message: fmt.Sprintf("卡片 %s 不属于当前话题", surfaceID)}
		}
		if existing.Generation != 0 && existing.Generation != caller.Generation {
			b.eng.surfaceStoreMu.Unlock()
			return "", mcp.ToolError{Message: fmt.Sprintf("卡片 %s 属于旧代次，不能跨代次更新", surfaceID)}
		}
		var targetIMSource *protocol.IMMessageSource
		if linkedTask != nil {
			targetIMSource = linkedTask.IMSource
		}
		if existing.IMSource != nil || existing.IMMessageID != nil {
			sameIM := existing.IMSource != nil && targetIMSource != nil &&
				existing.IMSource.ChannelID == targetIMSource.ChannelID &&
				existing.IMSource.ChatID == targetIMSource.ChatID
			// 仅当调用方传入了明确的新 task_id 且目标会话与原 IM 会话不一致时拒绝跨会话复用
			if (resolvedTaskID != nil && (existing.TaskID == nil || *existing.TaskID != *resolvedTaskID)) && !sameIM {
				b.eng.surfaceStoreMu.Unlock()
				return "", mcp.ToolError{Message: fmt.Sprintf("卡片 %s 已绑定到其他会话，不能跨会话复用，请省略 surface_id 创建新卡片", surfaceID)}
			}
		}
		surface = *existing
		surface.Components = params.Components
		if params.Data != nil {
			surface.Data = params.Data
		}
		if params.Title != nil && strings.TrimSpace(*params.Title) != "" {
			t := strings.TrimSpace(*params.Title)
			surface.Title = &t
		}
		if resolvedTaskID != nil {
			surface.TaskID = resolvedTaskID
		}
		if targetIMSource != nil && existing.IMMessageID == nil {
			surface.IMSource = targetIMSource
		}
		surface.ThreadID = caller.ThreadID
		surface.Generation = caller.Generation
		surface.Mode = mode
		surface.Status = protocol.SurfaceStatusActive
		if mode == protocol.SurfaceModeInteractive {
			surface.LastAction = nil
		}
		surface.IMReplyText = nil
		surface.UpdatedAt = nowTS
	} else {
		var titlePtr *string
		if params.Title != nil && strings.TrimSpace(*params.Title) != "" {
			t := strings.TrimSpace(*params.Title)
			titlePtr = &t
		}
		var imSrc *protocol.IMMessageSource
		if linkedTask != nil {
			imSrc = linkedTask.IMSource
		}
		surface = protocol.BotSurface{
			ID:         surfaceID,
			BotID:      caller.Bot.ID,
			ThreadID:   caller.ThreadID,
			Generation: caller.Generation,
			TaskID:     resolvedTaskID,
			IMSource:   imSrc,
			Mode:       mode,
			Status:     protocol.SurfaceStatusActive,
			Title:      titlePtr,
			Components: params.Components,
			Data:       params.Data,
			CreatedAt:  nowTS,
			UpdatedAt:  nowTS,
		}
	}
	upsertErr := b.eng.store.UpsertSurface(surface)
	b.eng.surfaceStoreMu.Unlock()
	if upsertErr != nil {
		return "", upsertErr
	}

	if mode == protocol.SurfaceModeInteractive && resolvedTaskID != nil {
		b.eng.mutateTask(*resolvedTaskID, func(tk *protocol.DispatchTask) {
			if tk.Reply == nil {
				return
			}
			if !slices.Contains(tk.Reply.SurfaceIDs, surface.ID) {
				tk.Reply.SurfaceIDs = append(tk.Reply.SurfaceIDs, surface.ID)
			}
		})
	}
	b.notifyStoreChanged()

	if mode == protocol.SurfaceModeInteractive {
		return encodeCardResponseJSON(map[string]any{
			"surface_id": surface.ID,
			"status":     surface.Status,
		}), nil
	}

	dismissIfActive := func() {
		b.eng.doSync(func() {
			b.eng.dismissActiveBlockingSurfacesLocked(func(sf protocol.BotSurface) bool {
				return sf.ID == surface.ID
			})
		})
	}

	timer := time.NewTimer(b.eng.renderCardTimeout)
	defer timer.Stop()

	for {
		cur := b.loadSurface(surface.ID)
		if cur == nil || cur.Status == protocol.SurfaceStatusDismissed {
			return "用户取消了交互卡片（未作答）。请按你的判断继续，或换个方式询问。", nil
		}
		if cur.Status == protocol.SurfaceStatusResolved {
			resp := map[string]any{
				"surface_id": cur.ID,
				"status":     cur.Status,
			}
			if cur.LastAction != nil {
				act := map[string]any{"name": cur.LastAction.Name}
				if cur.LastAction.Context != nil {
					act["context"] = cur.LastAction.Context
				}
				if cur.LastAction.Data != nil {
					act["data"] = cur.LastAction.Data
				}
				resp["action"] = act
			}
			if cur.Data != nil {
				resp["data"] = cur.Data
			}
			return encodeCardResponseJSON(resp), nil
		}

		select {
		case <-waiterCh:
		case <-timer.C:
			dismissIfActive()
			return "用户未在规定时间内响应交互卡片（已超时）。请按你的判断继续。", nil
		case <-ctx.Done():
			dismissIfActive()
			return "", ctx.Err()
		case <-b.eng.stopCh:
			dismissIfActive()
			return "用户取消了交互卡片（未作答）。请按你的判断继续，或换个方式询问。", nil
		}
	}
}

func (b *engineMCPBackend) loadSurface(surfaceID string) *protocol.BotSurface {
	for _, sf := range b.eng.store.LoadSurfaces() {
		if sf.ID == surfaceID {
			cp := sf
			return &cp
		}
	}
	return nil
}

func encodeCardResponseJSON(obj map[string]any) string {
	data, err := json.Marshal(obj)
	if err != nil {
		return "{}"
	}
	return string(data)
}
