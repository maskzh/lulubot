package schedule

import (
	"strings"
	"sync"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// SessionAlertKind 独立定时后台会话异常跃迁告警类型。
type SessionAlertKind string

// 定时会话异常跃迁告警类型常量。
const (
	// SessionAlertBlocked 后台定时会话跃迁进入阻塞等待确认态。
	SessionAlertBlocked SessionAlertKind = "blocked"
	// SessionAlertError 后台定时会话跃迁进入错误态。
	SessionAlertError SessionAlertKind = "error"
)

// SessionAlert 需要提醒用户的后台定时会话异常跃迁事件。
type SessionAlert struct {
	Kind         SessionAlertKind
	Blocked      *protocol.BotBlockedPrompt
	ErrorMessage string
}

// ScheduleAlertTracker 定时任务投递失败提醒去重与后台会话异常跃迁判定（并发安全）。
// 仅对首次失败、错误内容变化或恢复后再次失败返回提醒，避免周期性失败造成通知刷屏。
type ScheduleAlertTracker struct {
	mu                           sync.Mutex
	lastNotifiedFailureBySchedID map[string]string
}

// NewAlertTracker 创建定时任务异常提醒去重追踪器。
func NewAlertTracker() *ScheduleAlertTracker {
	return &ScheduleAlertTracker{
		lastNotifiedFailureBySchedID: make(map[string]string),
	}
}

// RecordDeliveryFailure 记录自动触发失败：同任务同错误（忽略首尾空白）返回 false，首次失败或错误内容变化返回 true。
func (t *ScheduleAlertTracker) RecordDeliveryFailure(scheduleID, message string) bool {
	normalized := strings.TrimSpace(message)
	t.mu.Lock()
	defer t.mu.Unlock()
	if prev, ok := t.lastNotifiedFailureBySchedID[scheduleID]; ok && prev == normalized {
		return false
	}
	t.lastNotifiedFailureBySchedID[scheduleID] = normalized
	return true
}

// RecordDeliverySuccess 定时任务投递成功恢复后清除失败去重记录，后续再次失败时重新提醒。
func (t *ScheduleAlertTracker) RecordDeliverySuccess(scheduleID string) {
	t.mu.Lock()
	defer t.mu.Unlock()
	delete(t.lastNotifiedFailureBySchedID, scheduleID)
}

// Remove 删除定时任务时清理对应去重记录。
func (t *ScheduleAlertTracker) Remove(scheduleID string) {
	t.mu.Lock()
	defer t.mu.Unlock()
	delete(t.lastNotifiedFailureBySchedID, scheduleID)
}

// SessionAlertTransition 判定独立定时后台会话状态更新是否构成需要提醒用户的异常跃迁。
// 仅在非 blocked -> blocked 或非 error -> error 时返回告警；持续停留在同一异常态不重复打扰。
func SessionAlertTransition(previous *protocol.BotRuntimeStatus, current protocol.BotRuntimeStatus) *SessionAlert {
	if (previous == nil || previous.State != protocol.BotStateBlocked) && current.State == protocol.BotStateBlocked {
		return &SessionAlert{
			Kind:    SessionAlertBlocked,
			Blocked: current.Blocked,
		}
	}
	prevErr := NormalizedErrorMessage(previous)
	currErr := NormalizedErrorMessage(&current)
	if prevErr == "" && currErr != "" {
		return &SessionAlert{
			Kind:         SessionAlertError,
			ErrorMessage: currErr,
		}
	}
	return nil
}

// NormalizedErrorMessage 提取去除首尾空白后的非空错误信息。
func NormalizedErrorMessage(status *protocol.BotRuntimeStatus) string {
	if status == nil || status.ErrorMessage == nil {
		return ""
	}
	return strings.TrimSpace(*status.ErrorMessage)
}
