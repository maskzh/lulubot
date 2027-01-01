package engine

import (
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/mcp"
	"github.com/maskzh/lulubot/server/internal/protocol"
)

// installTestThreadCaller 为测试默认话题写入运行中的执行意图，返回与之精确匹配的 MCP 调用方身份。
func installTestThreadCaller(t *testing.T, eng *Engine, botID string) mcp.Caller {
	t.Helper()
	threadID := ""
	eng.doSync(func() {
		if th, _, found := eng.findThreadLocked(botID); found {
			threadID = th.ID
		}
	})
	if threadID != "" {
		waitForCondition(t, 5*time.Second, func() bool {
			idle := false
			eng.doSync(func() { idle = eng.workers[threadID] == nil })
			return idle
		}, "等待话题 Worker 空闲")
	}
	var caller mcp.Caller
	ok := eng.doSync(func() {
		bot, found := eng.findBotLocked(botID)
		if !found {
			return
		}
		th, _, found := eng.findThreadLocked(botID)
		if !found {
			return
		}
		gen := th.Generation
		if gen <= 0 {
			gen = 1
		}
		name := protocol.ThreadTerminalName(th.ID, gen)
		if _, _, err := eng.mutateThreadLocked(th.ID, func(cur *protocol.Thread) bool {
			cur.Generation = gen
			cur.Run = &protocol.ThreadRun{Generation: gen, TerminalName: name, State: protocol.ThreadRunRunning}
			return true
		}); err != nil {
			t.Fatalf("写入测试执行意图失败: %v", err)
		}
		caller = mcp.Caller{Bot: bot, ThreadID: th.ID, TerminalName: name, Generation: gen}
	})
	if !ok || caller.ThreadID == "" {
		t.Fatalf("安装测试调用方失败")
	}
	return caller
}

func TestP1CallerBindingRequiresExactRunAndRejectsStopping(t *testing.T) {
	e, _ := newAuditEngine(t)
	e.doSync(func() {
		e.bots = []protocol.Bot{{ID: "a"}, {ID: "b"}}
		e.threads = []protocol.Thread{{
			ID: "a", BotID: "a", Generation: 2, Status: protocol.ThreadStatusOpen,
			Run: &protocol.ThreadRun{Generation: 2, State: protocol.ThreadRunRunning, TerminalName: "legacy-a"},
		}}
		for _, item := range [][2]string{{"b", "legacy-a"}, {"a", protocol.ThreadTerminalName("a", 2)}} {
			if th, _, ok := e.resolveCallerThreadLocked(item[0], item[1]); ok {
				t.Fatalf("不应接受 bot=%s key=%s，实际 bot=%s term=%s", item[0], item[1], th.BotID, th.Run.TerminalName)
			}
		}
		e.threads[0].Run.State = protocol.ThreadRunStopping
	})
	e.doSync(func() {
		th, _, _ := e.findThreadLocked("a")
		if err := e.threadServiceErrLocked(th); err == nil {
			t.Fatalf("stopping 话题不得启动下一代")
		}
	})
}

func TestP1CloseThreadConcurrentSnapshotNoRace(t *testing.T) {
	e, _ := newAuditEngine(t)
	bot, err := e.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatal(err)
	}
	th, err := e.createThread(bot.ID, "并发关闭", nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	e.doSync(func() {
		started, beginErr := e.beginThreadRunStartingLocked(th.ID)
		if beginErr != nil {
			t.Error(beginErr)
			return
		}
		if _, _, markErr := e.markThreadRunRunningLocked(th.ID, started.Run.Generation); markErr != nil {
			t.Error(markErr)
		}
	})
	quit, done := make(chan struct{}), make(chan struct{})
	go func() {
		defer close(done)
		for {
			select {
			case <-quit:
				return
			default:
				e.doSync(func() { _ = e.openThreadsSnapshotLocked() })
			}
		}
	}()
	if _, err := e.closeThread(th.ID); err != nil {
		t.Fatal(err)
	}
	close(quit)
	<-done
}

func TestP1StaleBlockingSurfaceStaysActive(t *testing.T) {
	e, st := newAuditEngine(t)
	if err := st.UpsertBot(protocol.Bot{ID: "a", Name: "A"}); err != nil {
		t.Fatal(err)
	}
	if err := st.UpsertThread(protocol.Thread{ID: "a", BotID: "a", Title: "a", Kind: protocol.ThreadKindUser, Status: protocol.ThreadStatusOpen}); err != nil {
		t.Fatal(err)
	}
	e.doSync(func() {
		e.threads = []protocol.Thread{{
			ID: "a", BotID: "a", Status: protocol.ThreadStatusOpen, Generation: 2,
			Run: &protocol.ThreadRun{Generation: 2, State: protocol.ThreadRunRunning, TerminalName: "cur"},
		}}
	})
	now := protocol.NowTimestamp()
	if err := st.UpsertSurface(protocol.BotSurface{
		ID: "sf", BotID: "a", ThreadID: "a", Generation: 1, Mode: protocol.SurfaceModeBlocking,
		Status: protocol.SurfaceStatusActive, CreatedAt: now, UpdatedAt: now,
	}); err != nil {
		t.Fatal(err)
	}
	e.submitSurfaceAction(protocol.BotSurface{ID: "sf"}, "confirm", nil, nil)
	got := st.LoadSurfaces()[0]
	if got.LastAction != nil || got.Status != protocol.SurfaceStatusActive {
		t.Fatalf("旧代次阻塞卡片不得写入动作或转 resolved: %+v", got)
	}
}

func TestP1HookEmptySessionKeyDiscarded(t *testing.T) {
	e, _ := newAuditEngine(t)
	bot, err := e.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatal(err)
	}
	_ = installTestThreadCaller(t, e, bot.ID)
	var before protocol.ThreadSession
	e.doSync(func() {
		th, _, ok := e.findThreadLocked(bot.ID)
		if !ok {
			t.Fatal("默认话题缺失")
		}
		before = th.Session
	})
	e.handleHook(bot.ID, "", []byte(`{"hook_event_name":"PreToolUse","tool_name":"Read","tool_input":{"file_path":"/tmp/x"},"session_id":"manual-session"}`))
	e.doSync(func() {
		th, _, _ := e.findThreadLocked(bot.ID)
		if th.Session != before {
			t.Fatalf("空 sessionKey Hook 不应改写默认话题会话: %+v -> %+v", before, th.Session)
		}
		if _, exists := e.threadActivities[bot.ID]; exists {
			t.Fatalf("空 sessionKey Hook 不应写入活动")
		}
	})
}

// closePtr 生成 reply 的 close 参数指针，供内部单测显式指定关闭语义。
func closePtr(v bool) *bool { return &v }
