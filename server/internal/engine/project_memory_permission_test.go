package engine_test

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/engine"
	"github.com/maskzh/lulubot/server/internal/memory"
	"github.com/maskzh/lulubot/server/internal/protocol"
	rt "github.com/maskzh/lulubot/server/internal/runtime"
	"github.com/maskzh/lulubot/server/internal/secrets"
	"github.com/maskzh/lulubot/server/internal/transport"
)

// newProjectMemoryTestHarness 创建注入内存记忆后端的隔离引擎 harness。
func newProjectMemoryTestHarness(t *testing.T, memBackend *inMemoryMemoryBackend) *testHarness {
	t.Helper()
	root, err := os.MkdirTemp("", "lbmem-")
	if err != nil {
		t.Fatalf("创建短数据目录失败: %v", err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(root) })
	fakeHC := filepath.Join(root, "hc")
	if err := os.WriteFile(fakeHC, []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatalf("创建假 hc 失败: %v", err)
	}
	runner := newMockHerdrRunner()
	herdr := rt.NewHerdrRuntime(rt.HerdrOptions{
		Runner:        runner,
		BundledHCPath: fakeHC,
		SessionName:   "test-project-memory",
		Timings: &rt.Timings{
			SessionReadyWait:       20 * time.Millisecond,
			SessionReadyPoll:       5 * time.Millisecond,
			UnreportedStartupWait:  5 * time.Millisecond,
			DeliverySampleInterval: 5 * time.Millisecond,
			StableSamplesRequired:  2,
			DeliverySamples:        5,
			InitialDeliveryAttempt: 1,
		},
	})
	st := mustOpenTestStore(t, root)
	eng := engine.New(st, engine.Options{
		Build:                 "project-memory-test",
		HomeDirectory:         root,
		Runtime:               herdr,
		DisableEventFollower:  true,
		DisableScheduleLoop:   true,
		Memory:                memory.NewClientWithBackend(memBackend, memory.DefaultLocation(root)),
		Secrets:               secrets.New(secrets.NewMemoryStore(nil), nil),
		RenderCardTimeout:     5 * time.Second,
		TurnSettleDuration:    50 * time.Millisecond,
		ScheduleCheckInterval: 25 * time.Millisecond,
		AgentInstalledLookup:  func(string) bool { return true },
		RexInstalledDetector:  func() bool { return true },
	})
	if err := eng.Start(); err != nil {
		t.Fatalf("Engine Start 失败: %v", err)
	}
	sock := filepath.Join(root, "s.sock")
	srv := transport.NewServer(transport.ServerConfig{
		SocketPath:            sock,
		Build:                 "project-memory-test",
		GeneratedContentStore: st.GeneratedContentStore(),
		Handler:               eng,
		MacInvokeTimeout:      1 * time.Second,
	})
	if err := srv.Start(); err != nil {
		eng.Stop()
		t.Fatalf("Server Start 失败: %v", err)
	}
	eng.SetMacInvoker(srv.InvokeMac)
	t.Cleanup(func() {
		srv.Close()
		eng.Stop()
	})
	return &testHarness{t: t, root: root, sock: sock, store: st, runner: runner, eng: eng, srv: srv}
}

func setProjectStatusForTest(t *testing.T, h *testHarness, c *unixRPCClient, projectID, status string) {
	t.Helper()
	p := findProjectInStore(t, h, projectID)
	p.Status = status
	if err := h.store.UpsertProject(p); err != nil {
		t.Fatalf("更新项目状态失败: %v", err)
	}
	if r := c.call(protocol.MethodReload, nil); r.Error != nil {
		t.Fatalf("Reload 失败: %+v", r)
	}
}

func memoryToolText(t *testing.T, h *testHarness, c *unixRPCClient, botID, threadID, tool string, args map[string]any) string {
	t.Helper()
	r := mcpCallInThread(t, h, c, botID, threadID, tool, args)
	if r.Error != nil {
		t.Fatalf("%s 调用失败: %+v", tool, r.Error)
	}
	if r.Text == nil {
		t.Fatalf("%s 未返回文本: %+v", tool, r)
	}
	return *r.Text
}

func memoryToolError(t *testing.T, h *testHarness, c *unixRPCClient, botID, threadID, tool string, args map[string]any) string {
	t.Helper()
	r := mcpCallInThread(t, h, c, botID, threadID, tool, args)
	if r.Error == nil {
		t.Fatalf("%s 应被拒绝但成功了: %+v", tool, r)
	}
	return r.Error.Message
}

// TestProjectMemoryPermissionsEngine 验证引擎按命名空间实时判定项目记忆权限：
// 活跃项目普通成员可读写本项目记忆；归档/归档中项目对所有人与全局 Lead 一律只读；
// 全局 Lead 在单聊或其他项目中按记录 ID 写归档项目同样拒绝；跨项目越权拒绝。
func TestProjectMemoryPermissionsEngine(t *testing.T) {
	backend := newInMemoryMemoryBackend()
	h := newProjectMemoryTestHarness(t, backend)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	memberA := createNamedBot(t, h, c, lead, "MemMemberA")
	memberB := createNamedBot(t, h, c, lead, "MemMemberB")

	active := createProjectRPC(t, c, "活跃记忆项目", nil, lead.ID)
	inviteProjectRPC(t, c, active.ID, memberA.ID)
	archived := createProjectRPC(t, c, "已归档记忆项目", nil, lead.ID)
	inviteProjectRPC(t, c, archived.ID, memberA.ID)
	archiving := createProjectRPC(t, c, "归档中记忆项目", nil, lead.ID)
	inviteProjectRPC(t, c, archiving.ID, memberA.ID)
	other := createProjectRPC(t, c, "其他记忆项目", nil, lead.ID)
	inviteProjectRPC(t, c, other.ID, memberB.ID)
	setProjectStatusForTest(t, h, c, archived.ID, protocol.ProjectStatusArchived)
	setProjectStatusForTest(t, h, c, archiving.ID, protocol.ProjectStatusArchiving)

	activeNS := active.MemoryNamespace()
	archivedNS := archived.MemoryNamespace()
	archivingNS := archiving.MemoryNamespace()
	otherNS := other.MemoryNamespace()

	backend.mu.Lock()
	backend.records["m-active"] = memory.Record{ID: "m-active", Namespace: activeNS, Title: "活跃项目架构拍板", Content: "统一走项目记忆"}
	backend.records["m-archived"] = memory.Record{ID: "m-archived", Namespace: archivedNS, Title: "已归档项目记录", Content: "归档只读"}
	backend.records["m-archiving"] = memory.Record{ID: "m-archiving", Namespace: archivingNS, Title: "归档中项目记录", Content: "归档中只读"}
	backend.records["m-other"] = memory.Record{ID: "m-other", Namespace: otherNS, Title: "其他项目记录", Content: "跨项目机密"}
	backend.mu.Unlock()

	threadActive := createProjectThread(t, c, memberA.ID, "活跃项目话题", &active.ID, nil)

	// 活跃项目普通成员：按别名读写项目记忆
	saved := memoryToolText(t, h, c, memberA.ID, threadActive.ID, "bot_memory_save", map[string]any{
		"title": "成员拍板", "content": "采用方案 A", "namespace": "project",
	})
	if !strings.Contains(saved, activeNS) {
		t.Fatalf("活跃项目成员写入 project 别名应落到 %s，实际 %q", activeNS, saved)
	}
	if out := memoryToolText(t, h, c, memberA.ID, threadActive.ID, "bot_memory_update", map[string]any{
		"id": "m-active", "title": "成员更新后的架构拍板",
	}); !strings.Contains(out, "m-active") {
		t.Fatalf("活跃项目成员应可更新本项目记忆: %q", out)
	}
	if out := memoryToolText(t, h, c, memberA.ID, threadActive.ID, "bot_memory_search", map[string]any{
		"query": "架构拍板", "namespace": "project",
	}); !strings.Contains(out, "成员更新后的架构拍板") {
		t.Fatalf("活跃项目成员应可搜索本项目记忆: %q", out)
	}
	if out := memoryToolText(t, h, c, memberA.ID, threadActive.ID, "bot_memory_list", map[string]any{
		"namespace": "project",
	}); !strings.Contains(out, "成员更新后的架构拍板") {
		t.Fatalf("活跃项目成员应可列出本项目记忆: %q", out)
	}

	// 不能写 shared 或他人空间
	if msg := memoryToolError(t, h, c, memberA.ID, threadActive.ID, "bot_memory_save", map[string]any{
		"title": "越权", "content": "内容", "namespace": "shared",
	}); !strings.Contains(msg, "共享记忆只有 lead 能写") {
		t.Fatalf("普通成员写 shared 应被拒绝: %q", msg)
	}
	if msg := memoryToolError(t, h, c, memberA.ID, threadActive.ID, "bot_memory_save", map[string]any{
		"title": "越权", "content": "内容", "namespace": "bot-otherbot",
	}); !strings.Contains(msg, "只能修改自己") {
		t.Fatalf("普通成员写他人命名空间应被拒绝: %q", msg)
	}

	// 跨项目读写与按记录 ID 修改均拒绝
	if msg := memoryToolError(t, h, c, memberA.ID, threadActive.ID, "bot_memory_list", map[string]any{
		"namespace": otherNS,
	}); !strings.Contains(msg, "无权查看该项目记忆") {
		t.Fatalf("跨项目读取应被拒绝: %q", msg)
	}
	if msg := memoryToolError(t, h, c, memberA.ID, threadActive.ID, "bot_memory_save", map[string]any{
		"title": "越权", "content": "内容", "namespace": otherNS,
	}); !strings.Contains(msg, "无权修改该项目记忆") {
		t.Fatalf("跨项目写入应被拒绝: %q", msg)
	}
	if msg := memoryToolError(t, h, c, memberA.ID, threadActive.ID, "bot_memory_update", map[string]any{
		"id": "m-other", "title": "篡改",
	}); !strings.Contains(msg, "无权修改该项目记忆") {
		t.Fatalf("跨项目按记录 ID 更新应被拒绝: %q", msg)
	}
	if msg := memoryToolError(t, h, c, memberA.ID, threadActive.ID, "bot_memory_delete", map[string]any{
		"id": "m-other",
	}); !strings.Contains(msg, "无权修改该项目记忆") {
		t.Fatalf("跨项目按记录 ID 删除应被拒绝: %q", msg)
	}

	// 活跃项目成员从单聊直接使用真实项目 namespace 也能读写本项目记忆
	if out := memoryToolText(t, h, c, memberA.ID, memberA.ID, "bot_memory_save", map[string]any{
		"title": "单聊写入项目记忆", "content": "活跃项目成员可直写", "namespace": activeNS,
	}); !strings.Contains(out, activeNS) {
		t.Fatalf("活跃项目成员从单聊写本项目记忆应成功: %q", out)
	}

	// 归档中 / 已归档项目：成员可读不可写（含按 record ID 操作）
	if out := memoryToolText(t, h, c, memberA.ID, memberA.ID, "bot_memory_list", map[string]any{
		"namespace": archivedNS,
	}); !strings.Contains(out, "已归档项目记录") {
		t.Fatalf("归档项目成员应仍可读取项目记忆: %q", out)
	}
	if msg := memoryToolError(t, h, c, memberA.ID, threadActive.ID, "bot_memory_save", map[string]any{
		"title": "归档写入", "content": "内容", "namespace": archivedNS,
	}); !strings.Contains(msg, "项目记忆只读") {
		t.Fatalf("归档项目写入应被拒绝: %q", msg)
	}
	if msg := memoryToolError(t, h, c, memberA.ID, threadActive.ID, "bot_memory_update", map[string]any{
		"id": "m-archived", "title": "篡改",
	}); !strings.Contains(msg, "项目记忆只读") {
		t.Fatalf("归档项目按记录 ID 更新应被拒绝: %q", msg)
	}
	if msg := memoryToolError(t, h, c, memberA.ID, threadActive.ID, "bot_memory_delete", map[string]any{
		"id": "m-archiving",
	}); !strings.Contains(msg, "项目记忆只读") {
		t.Fatalf("归档中项目按记录 ID 删除应被拒绝: %q", msg)
	}

	// 全局 Lead 在单聊与其他项目上下文中：归档项目可读一律只读，按真实 namespace / record ID 均拒绝写入
	threadOther := createProjectThread(t, c, lead.ID, "其他项目话题", &other.ID, nil)
	for _, tc := range []struct {
		name     string
		threadID string
		ns       string
		recID    string
		title    string
	}{
		{"single-chat-archived", lead.ID, archivedNS, "m-archived", "已归档项目记录"},
		{"other-project-archived", threadOther.ID, archivedNS, "m-archived", "已归档项目记录"},
		{"single-chat-archiving", lead.ID, archivingNS, "m-archiving", "归档中项目记录"},
		{"other-project-archiving", threadOther.ID, archivingNS, "m-archiving", "归档中项目记录"},
	} {
		if out := memoryToolText(t, h, c, lead.ID, tc.threadID, "bot_memory_list", map[string]any{
			"namespace": tc.ns,
		}); !strings.Contains(out, tc.title) {
			t.Fatalf("[%s] 全局 Lead 应可读取归档项目记忆: %q", tc.name, out)
		}
		if msg := memoryToolError(t, h, c, lead.ID, tc.threadID, "bot_memory_save", map[string]any{
			"title": "归档写入", "content": "内容", "namespace": tc.ns,
		}); !strings.Contains(msg, "项目记忆只读") {
			t.Fatalf("[%s] 全局 Lead 写归档项目应被拒绝: %q", tc.name, msg)
		}
		if msg := memoryToolError(t, h, c, lead.ID, tc.threadID, "bot_memory_update", map[string]any{
			"id": tc.recID, "title": "篡改",
		}); !strings.Contains(msg, "项目记忆只读") {
			t.Fatalf("[%s] 全局 Lead 按记录 ID 更新归档项目应被拒绝: %q", tc.name, msg)
		}
		if msg := memoryToolError(t, h, c, lead.ID, tc.threadID, "bot_memory_delete", map[string]any{
			"id": tc.recID,
		}); !strings.Contains(msg, "项目记忆只读") {
			t.Fatalf("[%s] 全局 Lead 按记录 ID 删除归档项目应被拒绝: %q", tc.name, msg)
		}
	}
	if msg := memoryToolError(t, h, c, memberA.ID, memberA.ID, "bot_memory_save", map[string]any{
		"title": "归档写入", "content": "内容", "namespace": archivedNS,
	}); !strings.Contains(msg, "项目记忆只读") {
		t.Fatalf("成员从单聊写归档项目应被拒绝: %q", msg)
	}
}
