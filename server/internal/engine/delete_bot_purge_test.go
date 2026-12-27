package engine_test

import (
	"context"
	"os"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/engine"
	"github.com/maskzh/lulubot/server/internal/memory"
	"github.com/maskzh/lulubot/server/internal/protocol"
	rt "github.com/maskzh/lulubot/server/internal/runtime"
	"github.com/maskzh/lulubot/server/internal/secrets"
	"github.com/maskzh/lulubot/server/internal/store"
	"github.com/maskzh/lulubot/server/internal/transport"
)

type inMemoryMemoryBackend struct {
	mu      sync.Mutex
	records map[string]memory.Record
}

func newInMemoryMemoryBackend(initial ...memory.Record) *inMemoryMemoryBackend {
	recs := make(map[string]memory.Record, len(initial))
	for _, r := range initial {
		recs[r.ID] = r
	}
	return &inMemoryMemoryBackend{records: recs}
}

func (b *inMemoryMemoryBackend) List(_ context.Context, namespace string, limit int) ([]memory.Record, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	out := make([]memory.Record, 0, len(b.records))
	for _, r := range b.records {
		if namespace == "" || r.Namespace == namespace {
			out = append(out, r)
		}
	}
	if limit > 0 && len(out) > limit {
		out = out[:limit]
	}
	return out, nil
}

func (b *inMemoryMemoryBackend) Get(_ context.Context, id string) (*memory.Record, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	r, ok := b.records[id]
	if !ok {
		return nil, nil
	}
	return &r, nil
}

func (b *inMemoryMemoryBackend) Save(_ context.Context, namespace, title, content string, tags []string, _ string) (memory.Record, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	rec := memory.Record{ID: "m-new", Namespace: namespace, Title: title, Content: content, Tags: tags}
	b.records[rec.ID] = rec
	return rec, nil
}

func (b *inMemoryMemoryBackend) Update(_ context.Context, id string, title, content *string, tags *[]string) (memory.Record, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	r := b.records[id]
	if title != nil {
		r.Title = *title
	}
	if content != nil {
		r.Content = *content
	}
	if tags != nil {
		r.Tags = *tags
	}
	b.records[id] = r
	return r, nil
}

func (b *inMemoryMemoryBackend) Delete(_ context.Context, id string) error {
	b.mu.Lock()
	defer b.mu.Unlock()
	delete(b.records, id)
	return nil
}

func (b *inMemoryMemoryBackend) has(id string) bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	_, ok := b.records[id]
	return ok
}

func newDeleteBotTestHarness(t *testing.T, memBackend *inMemoryMemoryBackend) *testHarness {
	t.Helper()
	root := t.TempDir()
	fakeHC := filepath.Join(root, "hc")
	if err := os.WriteFile(fakeHC, []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatalf("创建假 hc 失败: %v", err)
	}
	runner := newMockHerdrRunner()
	herdr := rt.NewHerdrRuntime(rt.HerdrOptions{
		Runner:        runner,
		BundledHCPath: fakeHC,
		SessionName:   "test-delete-bot",
	})
	st := mustOpenTestStore(t, root)
	eng := engine.New(st, engine.Options{
		Build:                "delete-test",
		HomeDirectory:        root,
		Runtime:              herdr,
		DisableEventFollower: true,
		DisableScheduleLoop:  true,
		Memory:               memory.NewClientWithBackend(memBackend, memory.DefaultLocation(root)),
		Secrets:              secrets.New(secrets.NewMemoryStore(nil), nil),
		AgentInstalledLookup: func(string) bool { return true },
		RexInstalledDetector: func() bool { return true },
	})
	if err := eng.Start(); err != nil {
		t.Fatalf("Engine Start 失败: %v", err)
	}
	sockDir, err := os.MkdirTemp("/tmp", "lb-del-")
	if err != nil {
		eng.Stop()
		t.Fatalf("创建临时 socket 目录失败: %v", err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(sockDir) })
	sock := filepath.Join(sockDir, "s.sock")
	srv := transport.NewServer(transport.ServerConfig{
		SocketPath:            sock,
		Build:                 "delete-test",
		GeneratedContentStore: st.GeneratedContentStore(),
		Handler:               eng,
		MacInvokeTimeout:      time.Second,
	})
	if err := srv.Start(); err != nil {
		eng.Stop()
		t.Fatalf("Server Start 失败: %v", err)
	}
	t.Cleanup(func() {
		srv.Close()
		eng.Stop()
	})
	return &testHarness{t: t, root: root, sock: sock, store: st, runner: runner, eng: eng, srv: srv}
}

func TestDeleteBotPurgeDataOptionAndSafetyGuards(t *testing.T) {
	memBackend := newInMemoryMemoryBackend(
		memory.Record{ID: "m-shared", Namespace: memory.SharedNamespace, Title: "共享规则"},
	)
	h := newDeleteBotTestHarness(t, memBackend)
	c := h.dialUnix(protocol.ClientKindTool)

	claude := protocol.BuiltinAgents()[0]
	lead := *c.call(protocol.MethodCreateLead, map[string]any{"agent": claude}).Bot
	botKeep := *c.call(protocol.MethodCreateBot, map[string]any{"agent": claude}).Bot
	botPurge := *c.call(protocol.MethodCreateBot, map[string]any{"agent": claude}).Bot
	botExternal := *c.call(protocol.MethodCreateBot, map[string]any{"agent": claude}).Bot

	// 给外部路径 Bot 改成托管目录之外的自定义路径，验证即使 purgeData=true 也不会误删外部目录
	externalDir := filepath.Join(t.TempDir(), "user-project")
	if err := os.MkdirAll(externalDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(externalDir, "important.txt"), []byte("keep"), 0o644); err != nil {
		t.Fatal(err)
	}
	botExternal.WorkspacePath = externalDir
	if err := h.store.UpsertBot(botExternal); err != nil {
		t.Fatal(err)
	}
	if r := c.call(protocol.MethodReload, nil); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("reload 失败: %+v", r)
	}

	// 在 bots/shared 放一个协作文件，确保清理不会波及共享目录
	sharedFile := filepath.Join(h.root, "bots", store.BotsSharedDirName, "keep.txt")
	if err := os.MkdirAll(filepath.Dir(sharedFile), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(sharedFile, []byte("shared"), 0o644); err != nil {
		t.Fatal(err)
	}

	// 写入各自记忆
	memBackend.mu.Lock()
	memBackend.records["m-lead"] = memory.Record{ID: "m-lead", Namespace: lead.MemoryNamespace, Title: "Lead"}
	memBackend.records["m-keep"] = memory.Record{ID: "m-keep", Namespace: botKeep.MemoryNamespace, Title: "Keep"}
	memBackend.records["m-purge"] = memory.Record{ID: "m-purge", Namespace: botPurge.MemoryNamespace, Title: "Purge"}
	memBackend.records["m-ext"] = memory.Record{ID: "m-ext", Namespace: botExternal.MemoryNamespace, Title: "Ext"}
	memBackend.mu.Unlock()

	// 1. 默认（purgeData 未传 / false）：保留工作目录和记忆
	if r := c.call(protocol.MethodDeleteBot, map[string]any{"bot": botKeep}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("deleteBot 默认模式失败: %+v", r)
	}
	if _, err := os.Stat(botKeep.WorkspacePath); err != nil {
		t.Fatalf("默认删除应保留工作目录 %s: %v", botKeep.WorkspacePath, err)
	}
	if !memBackend.has("m-keep") {
		t.Fatal("默认删除应保留该 Bot 的专属记忆")
	}

	// 2. purgeData=true：删除托管工作目录和专属记忆，且保留 shared 与其他 Bot
	if r := c.call(protocol.MethodDeleteBot, map[string]any{"bot": botPurge, "purgeData": true}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("deleteBot purgeData=true 失败: %+v", r)
	}
	waitUntil(t, 2*time.Second, "botPurge 工作目录与记忆被清理", func() bool {
		_, err := os.Stat(botPurge.WorkspacePath)
		return os.IsNotExist(err) && !memBackend.has("m-purge")
	})
	if _, err := os.Stat(sharedFile); err != nil {
		t.Fatalf("bots/shared 不应被误删: %v", err)
	}
	if !memBackend.has("m-shared") || !memBackend.has("m-lead") {
		t.Fatal("shared 与 Lead 记忆不应被误删")
	}

	// 3. 外部路径 Bot 即使 purgeData=true 也不能删除托管目录外的路径（但其专属记忆仍正常清理）
	if r := c.call(protocol.MethodDeleteBot, map[string]any{"bot": botExternal, "purgeData": true}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("deleteBot external 失败: %+v", r)
	}
	waitUntil(t, 2*time.Second, "botExternal 专属记忆被清理", func() bool {
		return !memBackend.has("m-ext")
	})
	if _, err := os.Stat(filepath.Join(externalDir, "important.txt")); err != nil {
		t.Fatalf("托管目录之外的外部工作目录绝不能被删除: %v", err)
	}
}
