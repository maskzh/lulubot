package engine_test

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/engine"
	"github.com/maskzh/lulubot/server/internal/protocol"
	rt "github.com/maskzh/lulubot/server/internal/runtime"
	"github.com/maskzh/lulubot/server/internal/secrets"
	"github.com/maskzh/lulubot/server/internal/store"
	"github.com/maskzh/lulubot/server/internal/transport"
)

// newContentsTestHarness 使用短路径 /tmp 搭建最小引擎与 WebSocket 测试环境。
func newContentsTestHarness(t *testing.T) *testHarness {
	t.Helper()
	root, err := os.MkdirTemp("/tmp", "lb-content-")
	if err != nil {
		t.Fatalf("创建临时目录失败: %v", err)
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
		SessionName:   "test-content",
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
	st := store.NewFileStore(root)
	eng := engine.New(st, engine.Options{
		Build:                "content-test",
		HomeDirectory:        root,
		Runtime:              herdr,
		DisableEventFollower: true,
		DisableScheduleLoop:  true,
		Secrets:              secrets.New(secrets.NewMemoryStore(nil), nil),
		AgentInstalledLookup: func(string) bool { return true },
		RexInstalledDetector: func() bool { return true },
	})
	if err := eng.Start(); err != nil {
		t.Fatalf("Engine Start 失败: %v", err)
	}
	sock := filepath.Join(root, "s.sock")
	srv := transport.NewServer(transport.ServerConfig{
		SocketPath:   sock,
		ListenAddr:   "127.0.0.1:0",
		Build:        "content-test",
		ContentStore: st.ContentStore(),
		Handler:      eng,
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

func storePublishParams(id, title string, html, botID, botName *string) store.ContentPublishParams {
	return store.ContentPublishParams{ID: id, Title: title, HTML: html, BotID: botID, BotName: botName}
}

func storeMediaParams(title, ext, mimeType string, botID, botName *string) store.ContentMediaParams {
	return store.ContentMediaParams{Data: []byte(title), Extension: ext, MimeType: mimeType, Title: title, BotID: botID, BotName: botName}
}

func TestEngineContentsSnapshotEventDeleteAndPurge(t *testing.T) {
	h := newContentsTestHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)

	claude := protocol.BuiltinAgents()[0]
	lead := *c.call(protocol.MethodCreateLead, map[string]any{"agent": claude}).Bot
	bot := *c.call(protocol.MethodCreateBot, map[string]any{"agent": claude}).Bot
	botID := bot.ID
	botName := bot.Name

	contents := h.store.ContentStore()
	html := "<h1>web</h1>"
	webMeta, err := contents.PublishContent(storePublishParams("web-page", "网页", &html, &botID, &botName))
	if err != nil {
		t.Fatalf("发布网页失败: %v", err)
	}
	imgMeta, err := contents.CreateSingleFile(protocol.ContentKindImage, storeMediaParams("图片", "png", "image/png", &botID, &botName))
	if err != nil {
		t.Fatalf("创建图片失败: %v", err)
	}
	vidMeta, err := contents.CreateSingleFile(protocol.ContentKindVideo, storeMediaParams("视频", "mp4", "video/mp4", &botID, &botName))
	if err != nil {
		t.Fatalf("创建视频失败: %v", err)
	}
	extMeta, err := contents.CreateSingleFile("custom-doc", storeMediaParams("扩展", "bin", "application/octet-stream", &botID, &botName))
	if err != nil {
		t.Fatalf("创建扩展内容失败: %v", err)
	}
	_ = lead

	// 1. 快照使用 contents 字段且覆盖全部 kind
	wsURL := "ws://" + h.srv.WebSocketAddr() + protocol.WebSocketPath
	sub := dialWS(t, wsURL)
	defer sub.close()
	sub.send(0, protocol.MethodHello, protocol.HelloParams{ProtocolVersion: protocol.Version, Build: "test", Client: protocol.ClientKindMobile})
	if reply, _ := sub.readUntilReply(0); reply.Kind != protocol.ReplyKindHello {
		t.Fatalf("hello 失败: %+v", reply)
	}
	sub.send(1, protocol.MethodSnapshot, nil)
	snapReply, _ := sub.readUntilReply(1)
	if snapReply.Kind != protocol.ReplyKindSnapshot || snapReply.Snapshot == nil {
		t.Fatalf("snapshot 失败: %+v", snapReply)
	}
	snap := snapReply.Snapshot.Snapshot
	if len(snap.Contents) != 4 {
		t.Fatalf("快照 contents 应有 4 条（含扩展 kind），实际 %d: %+v", len(snap.Contents), snap.Contents)
	}
	kindSet := map[string]bool{}
	for _, item := range snap.Contents {
		kindSet[item.Kind] = true
	}
	for _, kind := range []string{protocol.ContentKindWeb, protocol.ContentKindImage, protocol.ContentKindVideo, "custom-doc"} {
		if !kindSet[kind] {
			t.Fatalf("快照缺少 kind=%s：%+v", kind, snap.Contents)
		}
	}
	// 快照 JSON 使用 contents 字段，不输出旧 artifacts 字段
	snapJSON, _ := json.Marshal(snap)
	if !strings.Contains(string(snapJSON), `"contents":`) || strings.Contains(string(snapJSON), `"artifacts":`) {
		t.Fatalf("快照应只输出 contents 字段: %s", snapJSON)
	}

	// 2. deleteContent 删除内容并广播 contents 事件
	sub.send(2, protocol.MethodDeleteContent, map[string]any{"id": imgMeta.ID})
	delReply, events := sub.readUntilReply(2)
	if delReply.Kind != protocol.ReplyKindOK || delReply.Error != nil {
		t.Fatalf("deleteContent 失败: %+v", delReply)
	}
	var sawContentsEvent bool
	for _, ev := range events {
		if ev.Event == nil || ev.Event.Event != protocol.EventContents {
			continue
		}
		var payload protocol.ContentsEventData
		if err := json.Unmarshal(ev.Event.Data, &payload); err != nil {
			t.Fatalf("解码 contents 事件失败: %v", err)
		}
		sawContentsEvent = true
		if len(payload.Contents) != 3 {
			t.Fatalf("contents 事件应包含剩余 3 条，实际 %d", len(payload.Contents))
		}
		for _, item := range payload.Contents {
			if item.ID == imgMeta.ID {
				t.Fatal("contents 事件不应再包含已删除内容")
			}
		}
	}
	if !sawContentsEvent {
		t.Fatalf("deleteContent 应广播 contents 事件，实际收到 events=%d", len(events))
	}
	if _, err := contents.LoadMeta(imgMeta.ID); err == nil {
		t.Fatal("deleteContent 后内容应从存储删除")
	}

	// 3. 旧 deleteArtifact 方法名作为薄兼容别名转发到同一实现
	sub.send(3, protocol.LegacyMethodDeleteArtifact, map[string]any{"id": vidMeta.ID})
	legacyReply, _ := sub.readUntilReply(3)
	if legacyReply.Kind != protocol.ReplyKindOK || legacyReply.Error != nil {
		t.Fatalf("deleteArtifact 兼容别名失败: %+v", legacyReply)
	}
	if _, err := contents.LoadMeta(vidMeta.ID); err == nil {
		t.Fatal("deleteArtifact 别名也应删除内容")
	}

	// 4. 删除 Bot purgeData=true 按 meta.botId 清理剩余全部类型内容（网页 + 扩展 kind）
	if r := c.call(protocol.MethodDeleteBot, map[string]any{"bot": bot, "purgeData": true}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("deleteBot purgeData 失败: %+v", r)
	}
	waitUntil(t, 3*time.Second, "删除 Bot 后按 meta.botId 清理全部生成内容", func() bool {
		return len(contents.List(botID)) == 0
	})
	if _, err := contents.LoadMeta(webMeta.ID); err == nil {
		t.Fatal("网页内容应随 Bot purgeData 删除")
	}
	if _, err := contents.LoadMeta(extMeta.ID); err == nil {
		t.Fatal("扩展 kind 内容应随 Bot purgeData 删除")
	}
}
