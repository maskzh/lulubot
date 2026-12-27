package main

import (
	"bytes"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/engine"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
	"github.com/maskzh/lulubot/server/internal/transport"
)

func TestBotCLILocalAndRemoteExportImport(t *testing.T) {
	// 1. 构造源本地数据目录（含 Bot + 工作区 + Artifact）
	srcHome := filepath.Join(t.TempDir(), "src-home")
	srcStore := store.NewFileStore(srcHome)
	if err := srcStore.Bootstrap(); err != nil {
		t.Fatal(err)
	}
	if err := srcStore.SaveAgents([]protocol.ExternalAgent{
		{ID: "pi", Name: "Pi", Command: []string{"pi"}, Integration: protocol.IntegrationPi},
	}); err != nil {
		t.Fatal(err)
	}
	ws := filepath.Join(srcHome, "bots", "bot-demo")
	if err := os.MkdirAll(ws, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(ws, "AGENTS.md"), []byte("Demo Bot\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := srcStore.UpsertBot(protocol.Bot{
		ID:              "bot-demo-1",
		Name:            "DemoBot",
		AgentID:         "pi",
		WorkspacePath:   ws,
		MemoryNamespace: "bot-demo",
		CreatedAt:       protocol.Timestamp{Time: time.Now().UTC()},
	}); err != nil {
		t.Fatal(err)
	}
	artBotID := "bot-demo-1"
	artBotName := "DemoBot"
	artHTML := "<html>ok</html>"
	if _, err := srcStore.GeneratedContentStore().PublishGeneratedContent(store.GeneratedContentPublishParams{
		ID:      "cli-art",
		Title:   "CLI 作品",
		BotID:   &artBotID,
		BotName: &artBotName,
		HTML:    &artHTML,
	}); err != nil {
		t.Fatal(err)
	}

	// 2. CLI 本地导出（按 Bot 名称查找）
	archiveFile := filepath.Join(t.TempDir(), "demo.lulubot-bot.tar.gz")
	var out, errOut bytes.Buffer
	code := run([]string{"bot", "export", "--home", srcHome, "-o", archiveFile, "DemoBot"}, &out, &errOut)
	if code != exitCodeOK {
		t.Fatalf("bot export 失败（code=%d）：%s", code, errOut.String())
	}
	if !strings.Contains(out.String(), "生成内容：1") {
		t.Fatalf("导出输出应包含生成内容计数：%s", out.String())
	}

	// 3. CLI 本地导入到目标数据目录
	dstHome := filepath.Join(t.TempDir(), "dst-home")
	dstStore := store.NewFileStore(dstHome)
	if err := dstStore.Bootstrap(); err != nil {
		t.Fatal(err)
	}
	if err := dstStore.SaveAgents([]protocol.ExternalAgent{
		{ID: "pi", Name: "Pi", Command: []string{"pi"}, Integration: protocol.IntegrationPi},
	}); err != nil {
		t.Fatal(err)
	}
	out.Reset()
	errOut.Reset()
	code = run([]string{"bot", "import", "--home", dstHome, archiveFile}, &out, &errOut)
	if code != exitCodeOK {
		t.Fatalf("bot import 失败（code=%d）：%s", code, errOut.String())
	}
	if _, err := dstStore.GeneratedContentStore().LoadMeta("cli-art"); err != nil {
		t.Fatalf("本地导入后未恢复生成内容：%v", err)
	}

	// 4. 启动带 Engine 的远程 HTTP 测试服务，验证 CLI --server 跨服导出与克隆导入
	// CLI 本地导入已把 dstHome 迁为 SQLite 单库，测试服务直接打开同一个 SQLStore。
	dstSQL, err := store.Open(dstHome, store.OpenOptions{Mode: store.OpenModeCLI})
	if err != nil {
		t.Fatalf("打开目标 SQLStore 失败：%v", err)
	}
	defer dstSQL.Close()
	t.Setenv("PATH", "")
	eng := engine.New(dstSQL, engine.Options{HomeDirectory: dstHome})
	eng.Start()
	defer eng.Stop()

	srv := transport.NewServer(transport.ServerConfig{
		Token:                 "tok-xyz",
		GeneratedContentStore: dstSQL.GeneratedContentStore(),
		ArchiveHandler:        eng,
		Handler:               eng,
	})
	httpSrv := httptest.NewServer(srv.HTTPHandler())
	defer httpSrv.Close()

	remoteArchive := filepath.Join(t.TempDir(), "remote.lulubot-bot.tar.gz")
	out.Reset()
	errOut.Reset()
	code = run([]string{"bot", "export", "--server", httpSrv.URL, "--token", "tok-xyz", "-o", remoteArchive, "bot-demo-1"}, &out, &errOut)
	if code != exitCodeOK {
		t.Fatalf("远程 bot export 失败（code=%d）：%s", code, errOut.String())
	}

	out.Reset()
	errOut.Reset()
	code = run([]string{"bot", "import", "--server", httpSrv.URL, "--token", "tok-xyz", "--mode", "clone", "--name", "DemoClone", remoteArchive}, &out, &errOut)
	if code != exitCodeOK {
		t.Fatalf("远程 bot import 失败（code=%d）：%s", code, errOut.String())
	}
	if !strings.Contains(out.String(), "DemoClone") || !strings.Contains(out.String(), "cli-art → cli-art-2") {
		t.Fatalf("远程克隆导入输出不符合预期：%s", out.String())
	}
	if _, err := dstSQL.GeneratedContentStore().LoadMeta("cli-art-2"); err != nil {
		t.Fatalf("远程克隆导入后未重映射生成内容 为 cli-art-2：%v", err)
	}
}
