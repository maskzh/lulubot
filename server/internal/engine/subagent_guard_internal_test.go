package engine

import (
	"context"
	"strings"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/mcp"
	"github.com/maskzh/lulubot/server/internal/protocol"
)

// TestThreadHasLiveSubagentLockedCoversPendingStart 验证 subagent_start 成功到后续刷新观测覆盖之间的判活窗口。
func TestThreadHasLiveSubagentLockedCoversPendingStart(t *testing.T) {
	e, _ := newAuditEngine(t)
	e.registerStartedSubagent("th-guard", "sub-guard-1")
	var live, other bool
	e.doSync(func() {
		live = e.threadHasLiveSubagentLocked("th-guard")
		other = e.threadHasLiveSubagentLocked("th-other")
	})
	if !live {
		t.Fatalf("同步启动登记期间应判定会话仍有运行中子代理")
	}
	if other {
		t.Fatalf("其他会话不应被该子代理登记影响")
	}
	// 刷新开始时已覆盖该登记的刷新（起始序号 >= requiredSeq）后应清除占位
	e.doSync(func() {
		e.subagentRefreshSeq++
		e.clearObservedSubagentStartsLocked(e.subagentRefreshSeq)
		live = e.threadHasLiveSubagentLocked("th-guard")
	})
	if live {
		t.Fatalf("刷新观测覆盖后应清除同步启动占位")
	}
}

// TestReplyCloseBlockedByRunningSubagent 覆盖运行中子代理守卫：
// 默认 reply 静默保持开放，显式 close=true 返回已忽略 close 提示。
func TestReplyCloseBlockedByRunningSubagent(t *testing.T) {
	setup := func(t *testing.T, markSubagent func(eng *Engine, threadID string)) (*Engine, *engineMCPBackend, mcp.Caller, string) {
		t.Helper()
		eng, _, lead, member, project, leadThread, _, _ := b2SetupProject(t)
		var dispatchThread protocol.Thread
		if !eng.doSync(func() {
			var err error
			dispatchThread, err = eng.createThreadRecordLocked(member, "派单会话", protocol.ThreadKindDispatch, nil, nil, &project.ID, &lead.ID)
			if err != nil {
				t.Errorf("创建派单会话失败: %v", err)
			}
		}) || dispatchThread.ID == "" {
			t.Fatalf("创建派单会话失败")
		}
		task := b2ProjectTask("task-sub-guard", lead, member, leadThread, dispatchThread, time.Now().UTC())
		stageAUpsertTask(t, eng, task)
		caller := installCallerOnThread(t, eng, member.ID, dispatchThread.ID)
		markSubagent(eng, dispatchThread.ID)
		return eng, &engineMCPBackend{eng: eng}, caller, task.ID
	}

	t.Run("default", func(t *testing.T) {
		eng, backend, caller, taskID := setup(t, func(eng *Engine, threadID string) {
			eng.registerStartedSubagent(threadID, "sub-guard-default")
		})
		result, err := backend.Reply(context.Background(), caller, taskID, "已处理完成", "", nil)
		if err != nil {
			t.Fatalf("reply 应照常成功: %v", err)
		}
		if strings.Contains(result, "已关闭本会话") || strings.Contains(result, "已忽略 close") {
			t.Fatalf("挂有运行中子代理时默认 reply 不应关闭或提示忽略: %q", result)
		}
		if th, _, _ := eng.findThreadLocked(caller.ThreadID); !th.IsOpen() {
			t.Fatalf("挂有运行中子代理时默认 reply 应保持开放: %+v", th)
		}
	})

	t.Run("explicit", func(t *testing.T) {
		eng, backend, caller, taskID := setup(t, func(eng *Engine, threadID string) {
			eng.doSync(func() {
				eng.subagentsByThread[threadID] = []protocol.SubagentTerminalInfo{{Name: "sub-guard-explicit", IsLive: true}}
			})
		})
		result, err := backend.Reply(context.Background(), caller, taskID, "已处理完成", "", closePtr(true))
		if err != nil {
			t.Fatalf("reply 应照常成功: %v", err)
		}
		if !strings.Contains(result, "已忽略 close：会话上还有运行中的子代理") {
			t.Fatalf("挂有运行中子代理时显式 close=true 应提示已忽略: %q", result)
		}
		if strings.Contains(result, "已关闭本会话") {
			t.Fatalf("挂有运行中子代理时不应提示已关闭: %q", result)
		}
		if th, _, _ := eng.findThreadLocked(caller.ThreadID); !th.IsOpen() {
			t.Fatalf("挂有运行中子代理时显式 close=true 应保持开放: %+v", th)
		}
	})
}
