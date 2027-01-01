package engine_test

import (
	"strings"
	"testing"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// TestDispatchReplyCloseTriStateRegression 回归：reply 的 close 三态语义，派单会话默认回传即关，close=false 保持开放，close=true 显式关闭。
func TestDispatchReplyCloseTriStateRegression(t *testing.T) {
	replyProjectDispatch := func(t *testing.T, closeArg map[string]any) (string, bool) {
		t.Helper()
		setup := adrSetupProjectDispatch(t)
		th := loadThread(t, setup.h, setup.dispatchThreadID)
		term := th.Run.TerminalName
		setup.h.runner.mu.Lock()
		setup.h.runner.liveStatus[term] = protocol.BotStateWorking
		setup.h.runner.mu.Unlock()
		args := map[string]any{"task_id": setup.dispatchTaskID, "text": "已处理完成"}
		for k, v := range closeArg {
			args[k] = v
		}
		r := mcpCallInThread(t, setup.h, setup.c, setup.member.ID, setup.dispatchThreadID, "reply", args)
		if r.Error != nil || r.Text == nil {
			t.Fatalf("reply 应照常成功: %+v", r)
		}
		return *r.Text, loadThread(t, setup.h, setup.dispatchThreadID).IsOpen()
	}

	t.Run("未传 close 默认自动关闭", func(t *testing.T) {
		text, open := replyProjectDispatch(t, nil)
		if strings.Contains(text, "已忽略 close") || !strings.Contains(text, "已关闭本会话") {
			t.Fatalf("未传 close 应自动关闭并提示: %q", text)
		}
		if open {
			t.Fatalf("未传 close 项目派单会话应已关闭")
		}
	})

	t.Run("显式 close=false 保持开放", func(t *testing.T) {
		text, open := replyProjectDispatch(t, map[string]any{"close": false})
		if strings.Contains(text, "已忽略 close") || strings.Contains(text, "已关闭本会话") {
			t.Fatalf("close=false 不应出现关闭或忽略提示: %q", text)
		}
		if !open {
			t.Fatalf("close=false 项目派单会话应保持开放")
		}
	})

	t.Run("显式 close=true 才关闭", func(t *testing.T) {
		text, open := replyProjectDispatch(t, map[string]any{"close": true})
		if !strings.Contains(text, "已关闭本会话") {
			t.Fatalf("close=true 应关闭并提示: %q", text)
		}
		if open {
			t.Fatalf("close=true 项目派单会话应已关闭")
		}
	})
}
