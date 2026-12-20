package archive

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/memory"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

type fakeMemoryBackend struct {
	mu      sync.Mutex
	nextID  int
	records []memory.Record
}

func (f *fakeMemoryBackend) List(_ context.Context, namespace string, limit int) ([]memory.Record, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	var out []memory.Record
	for _, r := range f.records {
		if namespace == "" || r.Namespace == namespace {
			out = append(out, r)
			if limit > 0 && len(out) >= limit {
				break
			}
		}
	}
	return out, nil
}

func (f *fakeMemoryBackend) Get(_ context.Context, id string) (*memory.Record, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	for _, r := range f.records {
		if r.ID == id {
			c := r
			return &c, nil
		}
	}
	return nil, nil
}

func (f *fakeMemoryBackend) Save(_ context.Context, namespace, title, content string, tags []string, _ string) (memory.Record, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.nextID++
	rec := memory.Record{
		ID:        "mem-" + string(rune('a'+f.nextID)),
		Namespace: namespace,
		Title:     title,
		Content:   content,
		Tags:      append([]string(nil), tags...),
		UpdatedAt: time.Now().UTC().Format(time.RFC3339),
	}
	f.records = append(f.records, rec)
	return rec, nil
}

func (f *fakeMemoryBackend) Update(_ context.Context, _ string, _, _ *string, _ *[]string) (memory.Record, error) {
	return memory.Record{}, nil
}

func (f *fakeMemoryBackend) Delete(_ context.Context, _ string) error {
	return nil
}

func strPtr(s string) *string { return &s }

func setupSourceServer(t *testing.T) (*store.FileStore, *fakeMemoryBackend, protocol.Bot) {
	t.Helper()
	root := filepath.Join(t.TempDir(), "src-home")
	st := store.NewFileStore(root)
	if err := st.Bootstrap(); err != nil {
		t.Fatalf("Bootstrap 失败：%v", err)
	}
	if err := st.SaveAgents([]protocol.ExternalAgent{
		{ID: "agy", Name: "AGY", Command: []string{"agy"}, Integration: protocol.IntegrationAgy},
		{ID: "pi", Name: "Pi", Command: []string{"pi"}, Integration: protocol.IntegrationPi},
	}); err != nil {
		t.Fatalf("SaveAgents 失败：%v", err)
	}

	wsPath := filepath.Join(root, "bots", "bot-lumi01")
	if err := os.MkdirAll(filepath.Join(wsPath, "topics"), 0o755); err != nil {
		t.Fatalf("创建 topics 目录失败：%v", err)
	}
	if err := os.MkdirAll(filepath.Join(wsPath, "inbox", "t1"), 0o755); err != nil {
		t.Fatalf("创建 inbox 目录失败：%v", err)
	}
	if err := os.MkdirAll(filepath.Join(wsPath, ".lulubot"), 0o755); err != nil {
		t.Fatalf("创建托管目录失败：%v", err)
	}
	if err := os.WriteFile(filepath.Join(wsPath, "AGENTS.md"), []byte("你是测试助手 Lumi。\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(wsPath, "topics", "2026-12-16-2300-abcd1234.jsonl"),
		[]byte(`{"role":"user","text":"查看 `+wsPath+`/inbox/t1/pic.png"}`+"\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(wsPath, "inbox", "t1", "pic.png"), []byte("PNGDATA"), 0o644); err != nil {
		t.Fatal(err)
	}
	// 运行期托管文件应被排除
	if err := os.WriteFile(filepath.Join(wsPath, ".mcp.json"), []byte(`{"secret":"local-only"}`), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(wsPath, ".lulubot", "runtime.tmp"), []byte("temp"), 0o644); err != nil {
		t.Fatal(err)
	}

	avatarPath := filepath.Join(st.AvatarsDir(), "bot-1.png")
	if err := os.MkdirAll(st.AvatarsDir(), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(avatarPath, []byte("AVATARPNG"), 0o644); err != nil {
		t.Fatal(err)
	}

	bot := protocol.Bot{
		ID:               "bot-1",
		Name:             "Lumi",
		AgentID:          "agy",
		WorkspacePath:    wsPath,
		HerdrSessionName: "bot-lumi01",
		MemoryNamespace:  "bot-lumi01",
		CreatedAt:        protocol.Timestamp{Time: time.Date(2026, 12, 16, 10, 0, 0, 0, time.UTC)},
		Summary:          strPtr("个人助理"),
		Avatar:           &avatarPath,
		IsLead:           true,
		Model:            strPtr("gemini-4-neon"),
		Effort:           strPtr("medium"),
		IMChannels: []protocol.IMChannelConfig{
			{
				ID:      "feishu",
				Kind:    "feishu",
				Enabled: true,
				Feishu: &protocol.FeishuChannelConfig{
					AppID:     "cli_xxx",
					AppSecret: "super-secret-token",
					Domain:    "feishu",
				},
			},
		},
	}
	if err := st.UpsertBot(bot); err != nil {
		t.Fatal(err)
	}

	// 单聊任务（应导出）与群聊任务（不应导出）
	now := protocol.Timestamp{Time: time.Date(2026, 12, 16, 12, 0, 0, 0, time.UTC)}
	if err := st.UpsertTask(protocol.DispatchTask{
		ID:        "task-1",
		BotID:     bot.ID,
		BotName:   bot.Name,
		Prompt:    "帮我看下附件",
		Status:    protocol.TaskStatusCompleted,
		CreatedAt: now,
		CWD:       strPtr(wsPath),
		Attachments: &protocol.MessageAttachments{
			Items: []protocol.AttachmentItem{
				{ID: "att-1", Kind: "image", DisplayName: "pic.png", PathOrURL: filepath.Join(wsPath, "inbox", "t1", "pic.png")},
			},
		},
	}); err != nil {
		t.Fatal(err)
	}
	if err := st.UpsertTask(protocol.DispatchTask{
		ID:        "group-task-1",
		BotID:     bot.ID,
		BotName:   bot.Name,
		GroupID:   strPtr("grp-1"),
		Prompt:    "群聊消息不应导出",
		Status:    protocol.TaskStatusCompleted,
		CreatedAt: now,
	}); err != nil {
		t.Fatal(err)
	}

	if err := st.UpsertSurface(protocol.BotSurface{
		ID:        "surf-1",
		BotID:     bot.ID,
		TaskID:    strPtr("task-1"),
		Mode:      protocol.SurfaceModeInteractive,
		Title:     strPtr("测试卡片"),
		CreatedAt: now,
		UpdatedAt: now,
	}); err != nil {
		t.Fatal(err)
	}

	if err := st.UpsertSchedule(protocol.BotSchedule{
		ID:        "sched-1",
		BotID:     bot.ID,
		Name:      "每日简报",
		Kind:      protocol.ScheduleKind{Type: protocol.ScheduleKindCron, Expression: strPtr("0 9 * * *")},
		Prompt:    "汇报今日日程",
		Enabled:   true,
		CreatedAt: now,
	}); err != nil {
		t.Fatal(err)
	}

	// 生成内容：1 个网页属于本 Bot（含两版），1 个属于其他 Bot（不应导出）
	if _, err := st.GeneratedContentStore().PublishGeneratedContent(store.GeneratedContentPublishParams{
		ID:      "demo-report",
		Title:   "报表 v1",
		BotID:   strPtr(bot.ID),
		BotName: strPtr(bot.Name),
		HTML:    strPtr("<html>v1</html>"),
	}); err != nil {
		t.Fatal(err)
	}
	if _, err := st.GeneratedContentStore().PublishGeneratedContent(store.GeneratedContentPublishParams{
		ID:      "demo-report",
		Title:   "报表 v2",
		BotID:   strPtr(bot.ID),
		BotName: strPtr(bot.Name),
		HTML:    strPtr("<html>v2</html>"),
	}); err != nil {
		t.Fatal(err)
	}
	if _, err := st.GeneratedContentStore().PublishGeneratedContent(store.GeneratedContentPublishParams{
		ID:      "other-bot-art",
		Title:   "其他 Bot 作品",
		BotID:   strPtr("bot-other"),
		BotName: strPtr("Other"),
		HTML:    strPtr("<html>other</html>"),
	}); err != nil {
		t.Fatal(err)
	}

	mem := &fakeMemoryBackend{}
	_, _ = mem.Save(context.Background(), bot.MemoryNamespace, "用户偏好", "回复简洁中文", []string{"pref"}, bot.AgentID)
	_, _ = mem.Save(context.Background(), "other-ns", "其他记忆", "不应导出", nil, "other")

	return st, mem, bot
}

func TestExportImportRoundtrip_CrossServerWithGeneratedContentsAndFallback(t *testing.T) {
	srcStore, srcMem, srcBot := setupSourceServer(t)

	var buf bytes.Buffer
	manifest, err := Export(context.Background(), Dependencies{
		Store:                 srcStore,
		GeneratedContentStore: srcStore.GeneratedContentStore(),
		Memory:                srcMem,
	}, srcBot.ID, &buf, ExportOptions{
		IncludeGeneratedContents: true,
		IncludeSecrets:           false,
	})
	if err != nil {
		t.Fatalf("Export 失败：%v", err)
	}
	if manifest.Counts.Memories != 1 || manifest.Counts.Tasks != 1 || manifest.Counts.Surfaces != 1 ||
		manifest.Counts.Schedules != 1 || manifest.Counts.GeneratedContents != 1 || manifest.Counts.WorkspaceFiles != 3 {
		t.Fatalf("Manifest 计数不符合预期：%+v", manifest.Counts)
	}

	// 准备目标服务器（仅配置 pi，验证跨服 Agent 降级与路径重写）
	dstRoot := filepath.Join(t.TempDir(), "dst-home")
	dstStore := store.NewFileStore(dstRoot)
	if err := dstStore.Bootstrap(); err != nil {
		t.Fatal(err)
	}
	if err := dstStore.SaveAgents([]protocol.ExternalAgent{
		{ID: "pi", Name: "Pi", Command: []string{"pi"}, Integration: protocol.IntegrationPi},
	}); err != nil {
		t.Fatal(err)
	}
	dstMem := &fakeMemoryBackend{}

	res, err := Import(context.Background(), Dependencies{
		Store:                 dstStore,
		GeneratedContentStore: dstStore.GeneratedContentStore(),
		Memory:                dstMem,
	}, bytes.NewReader(buf.Bytes()), ImportOptions{
		Mode:              ImportModeRestore,
		InstalledAgentIDs: []string{"pi"},
	})
	if err != nil {
		t.Fatalf("Import 失败：%v", err)
	}
	if res.Bot.ID != srcBot.ID || res.Bot.AgentID != "pi" {
		t.Fatalf("导入结果不符合预期：%+v", res.Bot)
	}
	if res.Counts.GeneratedContents != 1 || res.Counts.Memories != 1 || res.Counts.Tasks != 1 || res.Counts.Schedules != 1 {
		t.Fatalf("导入计数不符合预期：%+v", res.Counts)
	}

	// 验证目标 Bot 配置：密钥已剥离、模型已因 Agent 回退清空、头像已恢复到目标目录
	dstBots := dstStore.LoadBots()
	if len(dstBots) != 1 {
		t.Fatalf("目标服 Bot 数量应为 1，实际 %d", len(dstBots))
	}
	gotBot := dstBots[0]
	if gotBot.Model != nil || gotBot.Effort != nil {
		t.Fatalf("Agent 回退后应清空 Model/Effort，实际 model=%v effort=%v", gotBot.Model, gotBot.Effort)
	}
	if len(gotBot.IMChannels) != 1 || gotBot.IMChannels[0].Enabled || gotBot.IMChannels[0].Feishu.AppSecret != "" {
		t.Fatalf("默认导出应剥离 IM 密钥并暂停渠道：%+v", gotBot.IMChannels)
	}
	if gotBot.Avatar == nil || !strings.HasPrefix(*gotBot.Avatar, dstStore.AvatarsDir()) {
		t.Fatalf("头像路径未恢复到目标服 avatars 目录：%v", gotBot.Avatar)
	}
	if avatarBytes, err := os.ReadFile(*gotBot.Avatar); err != nil || string(avatarBytes) != "AVATARPNG" {
		t.Fatalf("头像内容不匹配：err=%v data=%q", err, string(avatarBytes))
	}

	// 验证工作区：托管文件未带入，topics 中路径已重写为目标工作区
	if _, err := os.Stat(filepath.Join(gotBot.WorkspacePath, ".mcp.json")); !os.IsNotExist(err) {
		t.Fatalf(".mcp.json 不应被导入")
	}
	topicData, err := os.ReadFile(filepath.Join(gotBot.WorkspacePath, "topics", "2026-12-16-2300-abcd1234.jsonl"))
	if err != nil {
		t.Fatalf("读取恢复后的 topic 文件失败：%v", err)
	}
	if !strings.Contains(string(topicData), gotBot.WorkspacePath) || strings.Contains(string(topicData), srcBot.WorkspacePath) {
		t.Fatalf("topic 文件中的工作区路径未正确重写：%s", string(topicData))
	}

	// 验证任务路径重写
	dstTasks := dstStore.LoadTasks()
	if len(dstTasks) != 1 || dstTasks[0].CWD == nil || *dstTasks[0].CWD != gotBot.WorkspacePath {
		t.Fatalf("任务 CWD 未重写为目标工作区：%+v", dstTasks)
	}
	if dstTasks[0].Attachments == nil || !strings.HasPrefix(dstTasks[0].Attachments.Items[0].PathOrURL, gotBot.WorkspacePath) {
		t.Fatalf("任务附件路径未重写：%+v", dstTasks[0].Attachments)
	}

	// 验证定时任务默认暂停
	dstSchedules := dstStore.LoadSchedules()
	if len(dstSchedules) != 1 || dstSchedules[0].Enabled {
		t.Fatalf("定时任务导入后应默认暂停：%+v", dstSchedules)
	}

	// 验证网页内容两版均已恢复
	artMeta, err := dstStore.GeneratedContentStore().LoadMeta("demo-report")
	if err != nil {
		t.Fatalf("生成内容未恢复：%v", err)
	}
	if artMeta.CurrentVersion != 2 || len(artMeta.Versions) != 2 {
		t.Fatalf("生成内容版本不完整：%+v", artMeta)
	}
	if _, err := dstStore.GeneratedContentStore().LoadMeta("other-bot-art"); err == nil {
		t.Fatalf("其他 Bot 的生成内容不应被导出")
	}

	// 验证记忆已恢复到目标命名空间
	mems, _ := dstMem.List(context.Background(), gotBot.MemoryNamespace, 100)
	if len(mems) != 1 || mems[0].Title != "用户偏好" {
		t.Fatalf("记忆未正确恢复：%+v", mems)
	}

	// 再次 restore 应报冲突
	_, err = Import(context.Background(), Dependencies{
		Store:                 dstStore,
		GeneratedContentStore: dstStore.GeneratedContentStore(),
		Memory:                dstMem,
	}, bytes.NewReader(buf.Bytes()), ImportOptions{Mode: ImportModeRestore})
	if !errors.Is(err, ErrBotAlreadyExists) {
		t.Fatalf("重复 restore 应返回 ErrBotAlreadyExists，实际：%v", err)
	}

	// clone 模式应分配新 ID、重映射 Artifact ID 且不抢占 Lead
	cloneRes, err := Import(context.Background(), Dependencies{
		Store:                 dstStore,
		GeneratedContentStore: dstStore.GeneratedContentStore(),
		Memory:                dstMem,
	}, bytes.NewReader(buf.Bytes()), ImportOptions{Mode: ImportModeClone})
	if err != nil {
		t.Fatalf("Clone 导入失败：%v", err)
	}
	if cloneRes.Bot.ID == gotBot.ID {
		t.Fatalf("Clone 应分配新 Bot ID")
	}
	if cloneRes.GeneratedContentIDMapping["demo-report"] != "demo-report-2" {
		t.Fatalf("Clone 生成内容 ID 冲突应自动重映射为 demo-report-2，实际：%+v", cloneRes.GeneratedContentIDMapping)
	}
	if _, err := dstStore.GeneratedContentStore().LoadMeta("demo-report-2"); err != nil {
		t.Fatalf("重映射后的生成内容 demo-report-2 不存在：%v", err)
	}

	// overwrite 模式应幂等覆盖且不重复写记忆
	_, err = Import(context.Background(), Dependencies{
		Store:                 dstStore,
		GeneratedContentStore: dstStore.GeneratedContentStore(),
		Memory:                dstMem,
	}, bytes.NewReader(buf.Bytes()), ImportOptions{Mode: ImportModeOverwrite})
	if err != nil {
		t.Fatalf("Overwrite 导入失败：%v", err)
	}
	memsAfterOverwrite, _ := dstMem.List(context.Background(), gotBot.MemoryNamespace, 100)
	if len(memsAfterOverwrite) != 1 {
		t.Fatalf("Overwrite 后记忆应去重保持 1 条，实际 %d", len(memsAfterOverwrite))
	}
}

func TestImportRejectsZipSlip(t *testing.T) {
	var buf bytes.Buffer
	gzw := gzip.NewWriter(&buf)
	tw := tar.NewWriter(gzw)
	hdr := &tar.Header{
		Name: "../escape.txt",
		Mode: 0o644,
		Size: 4,
	}
	if err := tw.WriteHeader(hdr); err != nil {
		t.Fatal(err)
	}
	if _, err := tw.Write([]byte("evil")); err != nil {
		t.Fatal(err)
	}
	_ = tw.Close()
	_ = gzw.Close()

	st := store.NewFileStore(filepath.Join(t.TempDir(), "home"))
	_ = st.Bootstrap()
	_, err := Import(context.Background(), Dependencies{Store: st, GeneratedContentStore: st.GeneratedContentStore()}, bytes.NewReader(buf.Bytes()), ImportOptions{})
	if !errors.Is(err, ErrInvalidArchive) {
		t.Fatalf("越界路径应返回 ErrInvalidArchive，实际：%v", err)
	}
}
