package store

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/util"
)

func strPtr(s string) *string { return &s }

func TestFileStoreDiskCompatibilityAndRoundTrip(t *testing.T) {
	root := t.TempDir()
	st := NewFileStore(root)
	if err := st.Bootstrap(); err != nil {
		t.Fatalf("Bootstrap 失败: %v", err)
	}

	// 验证停用的内置技能目录会被 Bootstrap 清理
	retiredDir := filepath.Join(root, "shared", "skills", RetiredInboxSkillName)
	if err := os.MkdirAll(retiredDir, 0o755); err != nil {
		t.Fatalf("创建旧技能目录失败: %v", err)
	}
	if err := st.Bootstrap(); err != nil {
		t.Fatalf("二次 Bootstrap 失败: %v", err)
	}
	if fileExists(retiredDir) {
		t.Fatalf("旧内置技能目录未被清理")
	}

	// 验证内置 Agents 合并与差异持久化规则
	agents := st.LoadAgents()
	if len(agents) != 4 || agents[0].ID != "claude-code" || agents[3].ID != "pi" {
		t.Fatalf("内置 Agent 顺序或数量不符: %+v", agents)
	}
	agents[1].Name = "Codex Custom"
	custom := protocol.ExternalAgent{
		ID:          "my-agent",
		Name:        "Alpha Agent",
		Command:     []string{"my-cli"},
		Integration: protocol.IntegrationCodex,
		IsBuiltin:   false,
	}
	agents = append(agents, custom)
	if err := st.SaveAgents(agents); err != nil {
		t.Fatalf("SaveAgents 失败: %v", err)
	}
	// 磁盘上应只存修改过的内置项和自定义项（2 项）
	rawAgents, err := os.ReadFile(filepath.Join(root, "config", "agents.json"))
	if err != nil {
		t.Fatalf("读取 agents.json 失败: %v", err)
	}
	var persistedAgents []protocol.ExternalAgent
	if err := json.Unmarshal(rawAgents, &persistedAgents); err != nil || len(persistedAgents) != 2 {
		t.Fatalf("agents.json 应只落盘 2 项差异配置: err=%v len=%d", err, len(persistedAgents))
	}
	reloadedAgents := st.LoadAgents()
	if len(reloadedAgents) != 5 || reloadedAgents[1].Name != "Codex Custom" || reloadedAgents[4].ID != "my-agent" {
		t.Fatalf("LoadAgents 合并结果不符: %+v", reloadedAgents)
	}

	// 验证 Bot 落盘整秒 UTC RFC3339 与 arrangeConversations
	ws1 := filepath.Join(root, "bots", "lulu")
	ws2 := filepath.Join(root, "bots", "coder")
	t1 := protocol.NewTimestamp(time.Date(2026, 12, 15, 9, 40, 1, 500*1e6, time.UTC))
	b1 := protocol.Bot{
		ID:               "bot-1",
		Name:             "Lulu",
		AgentID:          "codex",
		WorkspacePath:    ws1,
		HerdrSessionName: "bot-lulu",
		MemoryNamespace:  "bot-lulu",
		CreatedAt:        t1,
		IsLead:           true,
	}
	b2 := protocol.Bot{
		ID:               "bot-2",
		Name:             "Coder",
		AgentID:          "claude-code",
		WorkspacePath:    ws2,
		HerdrSessionName: "bot-coder",
		MemoryNamespace:  "bot-coder",
		CreatedAt:        t1,
	}
	if err := st.UpsertBot(b1); err != nil {
		t.Fatalf("UpsertBot b1 失败: %v", err)
	}
	if err := st.UpsertBot(b2); err != nil {
		t.Fatalf("UpsertBot b2 失败: %v", err)
	}
	botsRaw, err := os.ReadFile(filepath.Join(root, "state", "bots.json"))
	if err != nil {
		t.Fatalf("读取 bots.json 失败: %v", err)
	}
	if !strings.Contains(string(botsRaw), `"2026-12-15T09:40:01Z"`) {
		t.Fatalf("bots.json 落盘时间应为整秒 UTC: %s", botsRaw)
	}
	if err := st.ArrangeConversations([]string{"bot-2", "bot-1"}); err != nil {
		t.Fatalf("ArrangeConversations 失败: %v", err)
	}
	reordered := st.LoadBots()
	if len(reordered) != 2 || reordered[0].ID != "bot-2" {
		t.Fatalf("ArrangeConversations 后 Bot 顺序不符: %+v", reordered)
	}
	if order := st.LoadRailOrder(); len(order) != 2 || order[0] != "bot-2" {
		t.Fatalf("rail-order.json 不符: %+v", order)
	}

	// 验证 read-cursors.json 按 Unix 秒浮点数读写且保留 0.001s 回退精度
	if _, exists := st.LoadReadCursors(); exists {
		t.Fatalf("未写入前 LoadReadCursors 应返回 exists=false")
	}
	cursorTime := time.Date(2026, 12, 15, 9, 40, 0, 999*1e6, time.UTC)
	if err := st.SaveReadCursors(map[string]time.Time{"bot-1": cursorTime}); err != nil {
		t.Fatalf("SaveReadCursors 失败: %v", err)
	}
	rcRaw, err := os.ReadFile(filepath.Join(root, "state", "read-cursors.json"))
	if err != nil {
		t.Fatalf("读取 read-cursors.json 失败: %v", err)
	}
	var rcFloats map[string]float64
	if err := json.Unmarshal(rcRaw, &rcFloats); err != nil || rcFloats["bot-1"] <= 0 {
		t.Fatalf("read-cursors.json 磁盘格式必须为 [String: Double]: %s", rcRaw)
	}
	loadedCursors, exists := st.LoadReadCursors()
	if !exists {
		t.Fatalf("LoadReadCursors 应返回 exists=true")
	}
	wireCursor, _ := json.Marshal(protocol.NewTimestamp(loadedCursors["bot-1"]))
	if string(wireCursor) != `"2026-12-15T09:40:00.999Z"` {
		t.Fatalf("read-cursors 线协议毫秒精度丢失: got %s", wireCursor)
	}

	// 验证 config/server.json / agent-sessions.json / uploads 清空 / shared skills
	settings := protocol.DefaultServerSettings()
	settings.EnableRemoteAccess = true
	settings.BarkPushEnabled = true
	if err := st.SaveServerSettings(settings); err != nil {
		t.Fatalf("SaveServerSettings 失败: %v", err)
	}
	if !st.LoadServerSettings().EnableRemoteAccess || !st.LoadServerSettings().BarkPushEnabled {
		t.Fatalf("ServerSettings 往返失败")
	}
	if fileExists(filepath.Join(root, "state", "features.json")) {
		t.Fatalf("不应再写入 state/features.json")
	}
	if err := st.RecordAgentSession("bot-lulu", "sess-123"); err != nil {
		t.Fatalf("RecordAgentSession 失败: %v", err)
	}
	if st.LoadAgentSessions()["bot-lulu"] != "sess-123" {
		t.Fatalf("agent-sessions.json 往返失败")
	}
	uploadFile := filepath.Join(st.UploadsDir(), "u1", "a.txt")
	if err := util.WriteFileAtomic(uploadFile, []byte("hi"), 0o644); err != nil {
		t.Fatalf("写入上传测试文件失败: %v", err)
	}
	if err := st.ResetUploads(); err != nil {
		t.Fatalf("ResetUploads 失败: %v", err)
	}
	if fileExists(st.UploadsDir()) {
		t.Fatalf("ResetUploads 后 uploads 目录应被清空")
	}
	if err := os.MkdirAll(filepath.Join(root, "shared", "skills", "zeta"), 0o755); err != nil {
		t.Fatalf("创建 skill 目录失败: %v", err)
	}
	if err := os.MkdirAll(filepath.Join(root, "shared", "skills", "alpha"), 0o755); err != nil {
		t.Fatalf("创建 skill 目录失败: %v", err)
	}
	skills := st.ListSharedSkills()
	if len(skills) != 2 || skills[0] != "alpha" || skills[1] != "zeta" {
		t.Fatalf("ListSharedSkills 不符: %v", skills)
	}
}

func TestHistoryPaginationAndLossyDecode(t *testing.T) {
	root := t.TempDir()
	st := NewFileStore(root)
	if err := st.Bootstrap(); err != nil {
		t.Fatalf("Bootstrap 失败: %v", err)
	}
	ws := filepath.Join(root, "bots", "lulu")
	if err := os.MkdirAll(ws, 0o755); err != nil {
		t.Fatalf("创建工作区失败: %v", err)
	}
	baseTime := time.Date(2026, 12, 15, 10, 0, 0, 0, time.UTC)
	bot := protocol.Bot{
		ID:               "bot-1",
		Name:             "Lulu",
		AgentID:          "codex",
		WorkspacePath:    ws,
		HerdrSessionName: "bot-lulu",
		MemoryNamespace:  "bot-lulu",
		CreatedAt:        protocol.NewTimestamp(baseTime),
		IsLead:           true,
	}
	if err := st.UpsertBot(bot); err != nil {
		t.Fatalf("UpsertBot 失败: %v", err)
	}

	// 写入混合 3 种格式的 history.jsonl（带卡片包装行、裸 DispatchTask 行、损坏行）
	sf := protocol.BotSurface{
		ID:        "sf-1",
		BotID:     "bot-1",
		TaskID:    strPtr("t-1"),
		Mode:      protocol.SurfaceModeInteractive,
		Status:    protocol.SurfaceStatusResolved,
		CreatedAt: protocol.NewTimestamp(baseTime),
		UpdatedAt: protocol.NewTimestamp(baseTime),
	}
	rec1 := protocol.TaskHistoryRecord{
		Task: protocol.DispatchTask{
			ID:        "t-1",
			BotID:     "bot-1",
			BotName:   "Lulu",
			Prompt:    "p1",
			CreatedAt: protocol.NewTimestamp(baseTime),
			Status:    protocol.TaskStatusCompleted,
		},
		Surfaces: []protocol.BotSurface{sf},
	}
	bare2 := protocol.DispatchTask{
		ID:        "t-2",
		BotID:     "bot-1",
		BotName:   "Lulu",
		Prompt:    "p2",
		CreatedAt: protocol.NewTimestamp(baseTime.Add(time.Minute)),
		Status:    protocol.TaskStatusCompleted,
	}
	line1, _ := protocol.MarshalDisk(rec1, false)
	line2, _ := protocol.MarshalDisk(bare2, false)
	histContent := string(line1) + "\n{broken json\n" + string(line2) + "\n"
	if err := os.WriteFile(filepath.Join(ws, HistoryFileName), []byte(histContent), 0o644); err != nil {
		t.Fatalf("写入 history.jsonl 失败: %v", err)
	}

	// tasks.json 中放入 t-3 以及一条坏记录，测试 lossy 解码与合并分页
	t3 := protocol.DispatchTask{
		ID:        "t-3",
		BotID:     "bot-1",
		BotName:   "Lulu",
		Prompt:    "p3",
		CreatedAt: protocol.NewTimestamp(baseTime.Add(2 * time.Minute)),
		Status:    protocol.TaskStatusCompleted,
	}
	t3Raw, _ := protocol.MarshalDisk(t3, false)
	lossyTasks := `[` + string(t3Raw) + `, {"id": 12345}]`
	if err := os.WriteFile(filepath.Join(root, "state", "tasks.json"), []byte(lossyTasks), 0o644); err != nil {
		t.Fatalf("写入 tasks.json 失败: %v", err)
	}
	if loaded := st.LoadTasks(); len(loaded) != 1 || loaded[0].ID != "t-3" {
		t.Fatalf("lossy tasks 解码异常: %+v", loaded)
	}

	page1 := st.LoadTaskHistory("bot-1", nil, 2)
	if len(page1.Tasks) != 2 || page1.Tasks[0].ID != "t-2" || page1.Tasks[1].ID != "t-3" || !page1.HasMore {
		t.Fatalf("第一页分页不符: %+v", page1)
	}
	page2 := st.LoadTaskHistory("bot-1", strPtr("t-2"), 2)
	if len(page2.Tasks) != 1 || page2.Tasks[0].ID != "t-1" || page2.HasMore || len(page2.Surfaces) != 1 || page2.Surfaces[0].ID != "sf-1" {
		t.Fatalf("第二页分页及关联卡片不符: %+v", page2)
	}
}

func TestArtifactStorePublishResolveAndSecurity(t *testing.T) {
	root := t.TempDir()
	as := NewArtifactStore(root)

	htmlV1 := "<h1>v1</h1>"
	meta1, err := as.Publish(PublishParams{
		ID:    "demo-app",
		Title: "Demo",
		BotID: strPtr("bot-1"),
		HTML:  &htmlV1,
		Files: map[string][]byte{"assets/app.js": []byte("console.log(1)")},
	})
	if err != nil {
		t.Fatalf("发布 v1 失败: %v", err)
	}
	if meta1.CurrentVersion != 1 || len(meta1.Versions) != 1 {
		t.Fatalf("v1 元数据异常: %+v", meta1)
	}

	htmlV2 := "<h1>v2</h1>"
	meta2, err := as.Publish(PublishParams{
		ID:    "demo-app",
		Title: "Demo v2",
		HTML:  &htmlV2,
	})
	if err != nil || meta2.CurrentVersion != 2 || len(meta2.Versions) != 2 {
		t.Fatalf("发布 v2 失败: err=%v meta=%+v", err, meta2)
	}

	// 解析默认最新版本的 index.html 与指定 v1 的 js
	pathV2, mimeV2, err := as.ResolveFile("demo-app", nil, "")
	if err != nil || mimeV2 != "text/html; charset=utf-8" {
		t.Fatalf("解析 v2 index.html 失败: path=%s mime=%s err=%v", pathV2, mimeV2, err)
	}
	v1 := 1
	_, mimeJS, err := as.ResolveFile("demo-app", &v1, "assets/app.js")
	if err != nil || mimeJS != "application/javascript; charset=utf-8" {
		t.Fatalf("解析 v1 js 失败: mime=%s err=%v", mimeJS, err)
	}

	// 安全校验：禁止非法 ID、路径穿越、软链逃逸
	if IsValidArtifactID("../bad") || IsValidArtifactID("Upper") || IsValidArtifactID("-dash") {
		t.Fatalf("非法 Artifact ID 应被拦截")
	}
	if IsSafeRelativePath("../etc/passwd") || IsSafeRelativePath("/abs") || IsSafeRelativePath("a\\b") || IsSafeRelativePath("a//b") {
		t.Fatalf("非法相对路径应被拦截")
	}
	outside := filepath.Join(root, "secret.txt")
	_ = os.WriteFile(outside, []byte("secret"), 0o600)
	symlinkPath := filepath.Join(as.Dir(), "demo-app", "v2", "escape.txt")
	if err := os.Symlink(outside, symlinkPath); err != nil {
		t.Fatalf("创建逃逸软链失败: %v", err)
	}
	if _, _, err := as.ResolveFile("demo-app", nil, "escape.txt"); !errors.Is(err, ErrInvalidArtifactPath) {
		t.Fatalf("软链逃逸应返回 ErrInvalidArtifactPath, got: %v", err)
	}
}

func TestDeleteGroupSafetyPruneStrictAndLockFailure(t *testing.T) {
	root := t.TempDir()
	st := NewFileStore(root)
	if err := st.Bootstrap(); err != nil {
		t.Fatalf("Bootstrap 失败: %v", err)
	}

	// 1. DeleteGroup 拒绝越界 ID 和不存在的群，不得误删群目录外的文件
	victimDir := filepath.Join(root, "victim")
	if err := os.MkdirAll(victimDir, 0o755); err != nil {
		t.Fatal(err)
	}
	victimFile := filepath.Join(victimDir, "keep.txt")
	if err := os.WriteFile(victimFile, []byte("keep"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := st.DeleteGroup("../victim"); err != nil {
		t.Fatalf("越界 ID DeleteGroup 不应报错: %v", err)
	}
	if _, err := os.Stat(victimFile); err != nil {
		t.Fatalf("DeleteGroup 越界删除了外部目录: %v", err)
	}
	if err := st.DeleteGroup("non-existent-group"); err != nil {
		t.Fatalf("删除不存在的群不应报错: %v", err)
	}

	// 2. bots.json 损坏时 PruneOrphanedState 必须中止，不得清空任务与 history.jsonl
	bot := protocol.Bot{
		ID:               "bot-1",
		Name:             "Lulu",
		AgentID:          "claude-code",
		WorkspacePath:    filepath.Join(root, "bots", "bot-1"),
		HerdrSessionName: "bot-1",
		MemoryNamespace:  "bot-1",
		IsLead:           true,
	}
	if err := st.SaveBots([]protocol.Bot{bot}); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(bot.WorkspacePath, 0o755); err != nil {
		t.Fatal(err)
	}
	histPath := filepath.Join(bot.WorkspacePath, HistoryFileName)
	histRaw := []byte("{\"id\":\"h1\"}\n")
	if err := os.WriteFile(histPath, histRaw, 0o644); err != nil {
		t.Fatal(err)
	}
	tk := protocol.DispatchTask{
		ID:          "t-1",
		BotID:       bot.ID,
		BotName:     bot.Name,
		Prompt:      "hi",
		CreatedAt:   protocol.NowTimestamp(),
		Status:      protocol.TaskStatusCompleted,
		FollowUps:   []protocol.TaskFollowUp{},
		PostReplies: []protocol.TaskReply{},
		Steps:       []protocol.TaskStep{},
	}
	if err := st.UpsertTask(tk); err != nil {
		t.Fatal(err)
	}
	tasksBefore, err := os.ReadFile(st.tasksFile)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(st.botsFile, []byte("{corrupt json"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := st.PruneOrphanedState(); err == nil {
		t.Fatalf("bots.json 损坏时 PruneOrphanedState 必须返回错误")
	}
	tasksAfter, err := os.ReadFile(st.tasksFile)
	if err != nil || string(tasksAfter) != string(tasksBefore) {
		t.Fatalf("bots.json 损坏时 tasks.json 不应被修改")
	}
	histAfter, err := os.ReadFile(histPath)
	if err != nil || string(histAfter) != string(histRaw) {
		t.Fatalf("bots.json 损坏时 history.jsonl 不应被删除")
	}

	// 3. 文件锁路径不可用时 withLock 必须失败且不得执行写闭包
	badLockRoot := t.TempDir()
	badStore := NewFileStore(badLockRoot)
	if err := os.MkdirAll(badStore.runDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(badStore.runDir, 0o555); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(badStore.runDir, 0o755) })
	ran := false
	err = badStore.withLock(func() error {
		ran = true
		return nil
	})
	if err == nil || ran {
		t.Fatalf("文件锁不可用时 withLock 应报错且不执行写闭包：err=%v ran=%v", err, ran)
	}
}

func TestFileStoreDirectoryLayeringAndActivityCleanup(t *testing.T) {
	root := t.TempDir()
	st := NewFileStore(root)
	if err := st.Bootstrap(); err != nil {
		t.Fatalf("Bootstrap 失败: %v", err)
	}
	for _, dir := range []string{"config", "state", filepath.Join("run", ActivityDirName)} {
		if !fileExists(filepath.Join(root, dir)) {
			t.Fatalf("Bootstrap 应创建目录 %s", dir)
		}
	}

	// 配置文件与密钥文件均落在 config/ 下
	if err := st.SaveServerSettings(protocol.ServerSettings{BarkPushEnabled: true}); err != nil {
		t.Fatalf("SaveServerSettings 失败: %v", err)
	}
	if !fileExists(filepath.Join(root, "config", "server.json")) {
		t.Fatalf("server.json 应位于 config/")
	}
	if err := st.SaveSharedMCPs(nil); err != nil {
		t.Fatalf("SaveSharedMCPs 失败: %v", err)
	}
	if !fileExists(filepath.Join(root, "config", "mcps.json")) {
		t.Fatalf("mcps.json 应位于 config/")
	}

	bot := protocol.Bot{
		ID:               "bot-active",
		Name:             "Active",
		AgentID:          "codex",
		WorkspacePath:    filepath.Join(root, "bots", "bot-active"),
		HerdrSessionName: "bot-active",
		MemoryNamespace:  "bot-active",
		CreatedAt:        protocol.NowTimestamp(),
		IsLead:           true,
	}
	if err := st.UpsertBot(bot); err != nil {
		t.Fatalf("UpsertBot 失败: %v", err)
	}
	writeAct := func(botID string) string {
		path := filepath.Join(root, "run", ActivityDirName, sanitizeActivityName(botID)+".json")
		data, err := json.Marshal(protocol.BotActivity{BotID: botID, Kind: "thinking", UpdatedAt: protocol.NowTimestamp()})
		if err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, data, 0o644); err != nil {
			t.Fatal(err)
		}
		return path
	}
	activePath := writeAct(bot.ID)
	orphanPath := writeAct("bot-deleted")
	if acts := st.LoadActivities(); len(acts) != 2 {
		t.Fatalf("LoadActivities 应读取 run/activity 下两个文件，实际 %+v", acts)
	}
	// 删除 Bot 时应清理其活动文件
	writeAct("bot-remove-me")
	if err := st.UpsertBot(protocol.Bot{
		ID: "bot-remove-me", Name: "Remove", AgentID: "codex",
		WorkspacePath:    filepath.Join(root, "bots", "bot-remove-me"),
		HerdrSessionName: "bot-remove-me", MemoryNamespace: "bot-remove-me", CreatedAt: protocol.NowTimestamp(),
	}); err != nil {
		t.Fatalf("UpsertBot 失败: %v", err)
	}
	if err := st.DeleteBot("bot-remove-me"); err != nil {
		t.Fatalf("DeleteBot 失败: %v", err)
	}
	if fileExists(filepath.Join(root, "run", ActivityDirName, "bot-remove-me.json")) {
		t.Fatalf("DeleteBot 应删除对应活动文件")
	}

	if err := st.PruneOrphanedState(); err != nil {
		t.Fatalf("PruneOrphanedState 失败: %v", err)
	}
	if !fileExists(activePath) {
		t.Fatalf("现存 Bot 的活动文件不应被清理")
	}
	if fileExists(orphanPath) {
		t.Fatalf("孤儿活动文件应被清理")
	}
}
