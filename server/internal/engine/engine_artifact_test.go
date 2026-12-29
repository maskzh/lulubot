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

// newArtifactsTestHarness 使用短路径 /tmp 搭建最小引擎与 WebSocket 测试环境。
func newArtifactsTestHarness(t *testing.T) *testHarness {
	t.Helper()
	root, err := os.MkdirTemp("/tmp", "lb-artifacts-")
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
		SessionName:   "test-artifacts",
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
		Build:                "artifacts-test",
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
		SocketPath:    sock,
		ListenAddr:    "127.0.0.1:0",
		Build:         "artifacts-test",
		ArtifactStore: st.ArtifactStore(),
		Handler:       eng,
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

func artifactPublishParams(id, title string, html, botID, botName *string) store.ArtifactPublishParams {
	return store.ArtifactPublishParams{ID: id, Title: title, HTML: html, BotID: botID, BotName: botName}
}

func artifactMediaParams(title, ext, mimeType string, botID, botName *string) store.ArtifactMediaParams {
	return store.ArtifactMediaParams{Data: []byte(title), Extension: ext, MimeType: mimeType, Title: title, BotID: botID, BotName: botName}
}

func TestEngineArtifactsSnapshotEventDeleteAndPurge(t *testing.T) {
	h := newArtifactsTestHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)

	claude := protocol.BuiltinAgents()[0]
	lead := *c.call(protocol.MethodCreateLead, map[string]any{"agent": claude}).Bot
	bot := *c.call(protocol.MethodCreateBot, map[string]any{"agent": claude}).Bot
	botID := bot.ID
	botName := bot.Name

	artifacts := h.store.ArtifactStore()
	html := "<h1>web</h1>"
	webMeta, err := artifacts.PublishArtifact(artifactPublishParams("web-page", "网页", &html, &botID, &botName))
	if err != nil {
		t.Fatalf("发布网页失败: %v", err)
	}
	imgMeta, err := artifacts.CreateSingleFile(protocol.ArtifactKindImage, artifactMediaParams("图片", "png", "image/png", &botID, &botName))
	if err != nil {
		t.Fatalf("创建图片失败: %v", err)
	}
	if _, err := artifacts.CreateSingleFile(protocol.ArtifactKindVideo, artifactMediaParams("视频", "mp4", "video/mp4", &botID, &botName)); err != nil {
		t.Fatalf("创建视频失败: %v", err)
	}
	extMeta, err := artifacts.CreateSingleFile("custom-doc", artifactMediaParams("扩展", "bin", "application/octet-stream", &botID, &botName))
	if err != nil {
		t.Fatalf("创建扩展内容失败: %v", err)
	}
	_ = lead

	// 1. 快照使用 artifacts 字段且覆盖全部 kind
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
	if len(snap.Artifacts) != 4 {
		t.Fatalf("快照 artifacts 应有 4 条（含扩展 kind），实际 %d: %+v", len(snap.Artifacts), snap.Artifacts)
	}
	kindSet := map[string]bool{}
	for _, item := range snap.Artifacts {
		kindSet[item.Kind] = true
	}
	for _, kind := range []string{protocol.ArtifactKindWeb, protocol.ArtifactKindImage, protocol.ArtifactKindVideo, "custom-doc"} {
		if !kindSet[kind] {
			t.Fatalf("快照缺少 kind=%s：%+v", kind, snap.Artifacts)
		}
	}
	// 快照 JSON 使用 artifacts 字段
	snapJSON, _ := json.Marshal(snap)
	if !strings.Contains(string(snapJSON), `"artifacts":`) {
		t.Fatalf("快照应输出 artifacts 字段: %s", snapJSON)
	}

	// 2. deleteArtifact 删除内容并广播 artifacts 事件
	sub.send(2, protocol.MethodDeleteArtifact, map[string]any{"id": imgMeta.ID})
	delReply, events := sub.readUntilReply(2)
	if delReply.Kind != protocol.ReplyKindOK || delReply.Error != nil {
		t.Fatalf("deleteArtifact 失败: %+v", delReply)
	}
	var sawContentsEvent bool
	for _, ev := range events {
		if ev.Event == nil || ev.Event.Event != protocol.EventArtifacts {
			continue
		}
		var payload protocol.ArtifactsEventData
		if err := json.Unmarshal(ev.Event.Data, &payload); err != nil {
			t.Fatalf("解码 artifacts 事件失败: %v", err)
		}
		sawContentsEvent = true
		if len(payload.Artifacts) != 3 {
			t.Fatalf("artifacts 事件应包含剩余 3 条，实际 %d", len(payload.Artifacts))
		}
		for _, item := range payload.Artifacts {
			if item.ID == imgMeta.ID {
				t.Fatal("artifacts 事件不应再包含已删除内容")
			}
		}
	}
	if !sawContentsEvent {
		t.Fatalf("deleteArtifact 应广播 artifacts 事件，实际收到 events=%d", len(events))
	}
	if _, err := artifacts.LoadMeta(imgMeta.ID); err == nil {
		t.Fatal("deleteArtifact 后内容应从存储删除")
	}

	// 3. 删除 Bot purgeData=true 按 meta.botId 清理剩余全部类型内容（网页 + 扩展 kind）
	if r := c.call(protocol.MethodDeleteBot, map[string]any{"bot": bot, "purgeData": true}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("deleteBot purgeData 失败: %+v", r)
	}
	waitUntil(t, 3*time.Second, "删除 Bot 后按 meta.botId 清理全部制品", func() bool {
		return len(artifacts.List(botID)) == 0
	})
	if _, err := artifacts.LoadMeta(webMeta.ID); err == nil {
		t.Fatal("网页内容应随 Bot purgeData 删除")
	}
	if _, err := artifacts.LoadMeta(extMeta.ID); err == nil {
		t.Fatal("扩展 kind 内容应随 Bot purgeData 删除")
	}
}

func TestEngineSaveArtifactCoverBroadcastsOnlyWhenSaved(t *testing.T) {
	h := newArtifactsTestHarness(t)
	artifacts := h.store.ArtifactStore()
	html := "<h1>cover</h1>"
	webMeta, err := artifacts.PublishArtifact(artifactPublishParams("web-cover", "网页封面", &html, nil, nil))
	if err != nil {
		t.Fatalf("发布网页失败: %v", err)
	}
	coverV1 := []byte{0xFF, 0xD8, 0xFF, 0xE0, 0x01, 0xFF, 0xD9}
	coverV2 := []byte{0xFF, 0xD8, 0xFF, 0xE0, 0x02, 0xFF, 0xD9}

	wsURL := "ws://" + h.srv.WebSocketAddr() + protocol.WebSocketPath
	sub := dialWS(t, wsURL)
	defer sub.close()
	sub.send(0, protocol.MethodHello, protocol.HelloParams{ProtocolVersion: protocol.Version, Build: "test", Client: protocol.ClientKindMobile})
	if reply, _ := sub.readUntilReply(0); reply.Kind != protocol.ReplyKindHello {
		t.Fatalf("hello 失败: %+v", reply)
	}
	sub.send(10, protocol.MethodSnapshot, nil)
	if snapReply, _ := sub.readUntilReply(10); snapReply.Kind != protocol.ReplyKindSnapshot {
		t.Fatalf("snapshot 失败: %+v", snapReply)
	}

	// 首次保存：返回 OK 且广播 artifacts 事件（hasCover=true）
	sub.send(1, protocol.MethodSaveArtifactCover, map[string]any{"id": webMeta.ID, "version": 1, "data": coverV1})
	reply, events := sub.readUntilReply(1)
	if reply.Kind != protocol.ReplyKindOK || reply.Error != nil {
		t.Fatalf("saveArtifactCover 失败: %+v", reply)
	}
	var sawEvent bool
	for _, ev := range events {
		if ev.Event == nil || ev.Event.Event != protocol.EventArtifacts {
			continue
		}
		var payload protocol.ArtifactsEventData
		if err := json.Unmarshal(ev.Event.Data, &payload); err != nil {
			t.Fatalf("解码 artifacts 事件失败: %v", err)
		}
		for _, item := range payload.Artifacts {
			if item.ID == webMeta.ID && len(item.Versions) == 1 && item.Versions[0].HasCover {
				sawEvent = true
			}
		}
	}
	if !sawEvent {
		t.Fatalf("首次保存封面应广播 hasCover=true 的 artifacts 事件，实际 events=%d", len(events))
	}
	coverPath := filepath.Join(artifacts.Dir(), webMeta.ID, "covers", "v1.jpg")
	if disk, readErr := os.ReadFile(coverPath); readErr != nil || string(disk) != string(coverV1) {
		t.Fatalf("封面应落盘到 covers/v1.jpg: data=%v err=%v", disk, readErr)
	}

	// 重复保存：先写先赢返回 OK，不覆盖文件且不广播
	sub.send(2, protocol.MethodSaveArtifactCover, map[string]any{"id": webMeta.ID, "version": 1, "data": coverV2})
	reply, events = sub.readUntilReply(2)
	if reply.Kind != protocol.ReplyKindOK || reply.Error != nil {
		t.Fatalf("重复 saveArtifactCover 应返回 OK: %+v", reply)
	}
	if len(events) != 0 {
		t.Fatalf("未保存新封面不应广播 artifacts 事件，实际 events=%d", len(events))
	}
	if disk, _ := os.ReadFile(coverPath); string(disk) != string(coverV1) {
		t.Fatal("重复保存不应覆盖已有封面")
	}

	// 非法参数（非 JPEG）返回失败错误
	sub.send(3, protocol.MethodSaveArtifactCover, map[string]any{"id": webMeta.ID, "version": 1, "data": []byte("bad")})
	reply, _ = sub.readUntilReply(3)
	if reply.Error == nil {
		t.Fatalf("非法封面应返回失败: %+v", reply)
	}
}
