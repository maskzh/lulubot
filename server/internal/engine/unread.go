package engine

import (
	"sort"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// 未读计算相关常量。
const (
	// ManualUnreadRollbackOffset 手动标为未读时相对最新可计事件时间的回退偏移（0.001 秒）。
	ManualUnreadRollbackOffset = time.Millisecond
)

// UnreadEvent 一条可计入未读的事件记录。
type UnreadEvent struct {
	Date    time.Time
	EntryID string
}

// CountableUnreadEvents 提取指定会话下全部可计未读事件并按时间正序排列（与 Swift UnreadCalculator 口径一致）。
func CountableUnreadEvents(conversationID string, tasks []protocol.DispatchTask, surfaces []protocol.BotSurface) []UnreadEvent {
	events := make([]UnreadEvent, 0, len(tasks)+2)
	for _, task := range tasks {
		if task.ConversationID() != conversationID {
			continue
		}
		if task.FromBotID != nil || task.SenderBotID != nil || task.IMSource != nil {
			continue
		}
		if task.Status == protocol.TaskStatusContextReset || task.IsSystemMessage() {
			continue
		}
		if task.Reply != nil {
			events = append(events, UnreadEvent{
				Date:    task.Reply.CreatedAt.Time.UTC(),
				EntryID: "r-" + task.ID,
			})
		} else if task.Status == protocol.TaskStatusFailed {
			failedAt := task.CreatedAt.Time.UTC()
			if task.CompletedAt != nil {
				failedAt = task.CompletedAt.Time.UTC()
			}
			events = append(events, UnreadEvent{
				Date:    failedAt,
				EntryID: "n-" + task.ID,
			})
		}
	}

	for _, sf := range surfaces {
		if sf.BotID != conversationID ||
			sf.Mode != protocol.SurfaceModeBlocking ||
			sf.Status != protocol.SurfaceStatusActive ||
			sf.IMSource != nil {
			continue
		}
		events = append(events, UnreadEvent{
			Date:    sf.CreatedAt.Time.UTC(),
			EntryID: "",
		})
	}

	sort.Slice(events, func(i, j int) bool {
		if !events[i].Date.Equal(events[j].Date) {
			return events[i].Date.Before(events[j].Date)
		}
		return events[i].EntryID < events[j].EntryID
	})
	return events
}

// LatestUnreadEventDate 返回指定会话最新一条可计未读事件的时间戳。
func LatestUnreadEventDate(conversationID string, tasks []protocol.DispatchTask, surfaces []protocol.BotSurface) (time.Time, bool) {
	events := CountableUnreadEvents(conversationID, tasks, surfaces)
	if len(events) == 0 {
		return time.Time{}, false
	}
	return events[len(events)-1].Date, true
}

// UnreadRollbackCursor 计算手动「标为未读」所需的回退游标（最新事件时间减 1ms）；无可计事件返回 false。
func UnreadRollbackCursor(conversationID string, tasks []protocol.DispatchTask, surfaces []protocol.BotSurface) (time.Time, bool) {
	latest, ok := LatestUnreadEventDate(conversationID, tasks, surfaces)
	if !ok {
		return time.Time{}, false
	}
	return latest.Add(-ManualUnreadRollbackOffset), true
}

// EmptyConversationInitialCursor 返回空白新会话的初始已读游标（当前整秒减 1ms，避免同秒首条回复被误判已读）。
func EmptyConversationInitialCursor(now time.Time) time.Time {
	return time.Unix(now.UTC().Unix(), 0).UTC().Add(-ManualUnreadRollbackOffset)
}
