package engine_test

import (
	"bytes"
	"context"
	"encoding/json"
	"testing"

	"github.com/maskzh/lulubot/server/internal/archive"
	"github.com/maskzh/lulubot/server/internal/protocol"
)

func TestEngineImportBotArchiveBroadcastsArtifacts(t *testing.T) {
	h := newArtifactsTestHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	builtin := protocol.BuiltinAgents()[0]
	bot := *c.call(protocol.MethodCreateBot, map[string]any{"agent": builtin}).Bot
	botID, botName := bot.ID, bot.Name
	html := "<h1>archive</h1>"
	if _, err := h.store.ArtifactStore().PublishArtifact(artifactPublishParams("arc-doc", "归档页", &html, &botID, &botName)); err != nil {
		t.Fatalf("发布制品失败: %v", err)
	}

	var buf bytes.Buffer
	if _, err := h.eng.ExportBotArchive(context.Background(), bot.ID, &buf, archive.ExportOptions{IncludeArtifacts: true}); err != nil {
		t.Fatalf("导出归档失败: %v", err)
	}

	wsURL := "ws://" + h.srv.WebSocketAddr() + protocol.WebSocketPath
	sub := dialWS(t, wsURL)
	defer sub.close()
	sub.send(0, protocol.MethodHello, protocol.HelloParams{ProtocolVersion: protocol.Version, Build: "test", Client: protocol.ClientKindMobile})
	if reply, _ := sub.readUntilReply(0); reply.Kind != protocol.ReplyKindHello {
		t.Fatalf("hello 失败: %+v", reply)
	}
	// 先请求一次 snapshot 完成订阅注册
	sub.send(1, protocol.MethodSnapshot, nil)
	if reply, _ := sub.readUntilReply(1); reply.Kind != protocol.ReplyKindSnapshot {
		t.Fatalf("snapshot 失败: %+v", reply)
	}

	res, err := h.eng.ImportBotArchive(context.Background(), bytes.NewReader(buf.Bytes()), archive.ImportOptions{
		Mode:              archive.ImportModeClone,
		InstalledAgentIDs: []string{builtin.ID},
	})
	if err != nil {
		t.Fatalf("导入归档失败: %v", err)
	}
	mappedID := res.ArtifactIDMapping["arc-doc"]
	if mappedID == "" {
		t.Fatalf("Clone 导入应重映射制品 ID: %+v", res.ArtifactIDMapping)
	}

	// 发送一次 snapshot 作为同步点，读取此前广播的 artifacts 事件
	sub.send(2, protocol.MethodSnapshot, nil)
	_, events := sub.readUntilReply(2)
	var saw bool
	for _, ev := range events {
		if ev.Event == nil || ev.Event.Event != protocol.EventArtifacts {
			continue
		}
		var payload protocol.ArtifactsEventData
		if err := json.Unmarshal(ev.Event.Data, &payload); err != nil {
			t.Fatalf("解码 artifacts 事件失败: %v", err)
		}
		for _, item := range payload.Artifacts {
			if item.ID == mappedID {
				saw = true
			}
		}
	}
	if !saw {
		t.Fatalf("导入归档后应广播包含新制品 %s 的 artifacts 事件，实际 events=%d", mappedID, len(events))
	}
}
