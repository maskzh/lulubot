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
	// defaultProjectNamespace 当前会话所属项目的记忆命名空间，用于默认搜索附带本项目范围。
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

	var (
		resolvedTaskID  *string
		linkedTask      *protocol.DispatchTask
		candidateSurf   protocol.BotSurface
		interactiveMode bool
		existingErr     error
	)
	if !b.eng.doSync(func() {
		if params.TaskID != nil && strings.TrimSpace(*params.TaskID) != "" {
			tid := strings.TrimSpace(*params.TaskID)
			for _, tk := range b.eng.tasks {
				if tk.ID == tid {
					cp := cloneTaskSnapshot(tk)
					linkedTask = &cp
					break
				}
			}
			if linkedTask == nil {
				existingErr = mcp.ToolError{Message: fmt.Sprintf("没有找到任务 %s", tid)}
				return
			}
			if linkedTask.BotID != caller.Bot.ID || (caller.ThreadID != "" && linkedTask.ThreadID != caller.ThreadID) {
				existingErr = mcp.ToolError{Message: fmt.Sprintf("任务 %s 不属于当前会话", tid)}
				return
			}
			resolvedTaskID = &tid
		} else {
			for i := range b.eng.tasks {
				tk := b.eng.tasks[i]
				if tk.BotID == caller.Bot.ID && tk.ThreadID == caller.ThreadID && tk.Status == protocol.TaskStatusRunning && tk.IMSource != nil {
					if linkedTask == nil || tk.CreatedAt.After(linkedTask.CreatedAt.Time) {
						cp := cloneTaskSnapshot(tk)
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
		interactiveMode = mode == protocol.SurfaceModeInteractive

		var existing *protocol.BotSurface
		for _, sf := range b.eng.surfaces {
			if sf.ID == surfaceID {
				cp := cloneSurfaceSnapshot(sf)
				existing = &cp
				break
			}
		}
		var surface protocol.BotSurface
		if existing != nil {
			existingThreadID := b.eng.surfaceThreadID(*existing)
			if existing.BotID != caller.Bot.ID || existingThreadID != caller.ThreadID {
				existingErr = mcp.ToolError{Message: fmt.Sprintf("卡片 %s 不属于当前会话", surfaceID)}
				return
			}
			if existing.Generation != 0 && existing.Generation != caller.Generation {
				existingErr = mcp.ToolError{Message: fmt.Sprintf("卡片 %s 属于旧代次，不能跨代次更新", surfaceID)}
				return
			}
			var targetIMSource *protocol.IMMessageSource
			if linkedTask != nil {
				targetIMSource = linkedTask.IMSource
			}
			if existing.IMSource != nil || existing.IMMessageID != nil {
				sameIM := existing.IMSource != nil && targetIMSource != nil &&
					existing.IMSource.ChannelID == targetIMSource.ChannelID &&
					existing.IMSource.ChatID == targetIMSource.ChatID
				if (resolvedTaskID != nil && (existing.TaskID == nil || *existing.TaskID != *resolvedTaskID)) && !sameIM {
					existingErr = mcp.ToolError{Message: fmt.Sprintf("卡片 %s 已绑定到其他会话，不能跨会话复用，请省略 surface_id 创建新卡片", surfaceID)}
					return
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
		candidateSurf = surface
		if err := b.eng.commitLocked(func(s *txSession) error {
			if err := s.PutSurface(candidateSurf, nil); err != nil {
				return err
			}
			if interactiveMode && resolvedTaskID != nil {
				_, _, err := b.eng.mutateTaskCondTx(s, *resolvedTaskID, func(tk *protocol.DispatchTask) bool {
					if tk.Reply == nil {
						return false
					}
					if !slices.Contains(tk.Reply.SurfaceIDs, candidateSurf.ID) {
						tk.Reply.SurfaceIDs = append(tk.Reply.SurfaceIDs, candidateSurf.ID)
					}
					return true
				})
				return err
			}
			return nil
		}); err != nil {
			existingErr = err
			return
		}
	}) {
		return "", mcp.ToolError{Message: "引擎正在停止"}
	}
	if existingErr != nil {
		return "", existingErr
	}
	b.notifyStoreChanged()

	if interactiveMode {
		return encodeCardResponseJSON(map[string]any{
			"surface_id": candidateSurf.ID,
			"status":     candidateSurf.Status,
		}), nil
	}

	var waiterCh chan struct{}
	waiterCh = b.eng.registerBlockingSurfaceWaiter(surfaceID)
	defer b.eng.unregisterBlockingSurfaceWaiter(surfaceID, waiterCh)

	dismissIfActive := func() {
		b.eng.doSync(func() {
			b.eng.dismissActiveBlockingSurfacesLocked(func(sf protocol.BotSurface) bool {
				return sf.ID == surfaceID
			})
		})
	}

	timer := time.NewTimer(b.eng.renderCardTimeout)
	defer timer.Stop()

	for {
		cur := b.loadSurface(surfaceID)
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
	var found *protocol.BotSurface
	b.eng.doSync(func() {
		for _, sf := range b.eng.surfaces {
			if sf.ID == surfaceID {
				cp := cloneSurfaceSnapshot(sf)
				found = &cp
				return
			}
		}
	})
	return found
}

func encodeCardResponseJSON(obj map[string]any) string {
	data, err := json.Marshal(obj)
	if err != nil {
		return "{}"
	}
	return string(data)
}
