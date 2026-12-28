package engine

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/adapter"
	"github.com/maskzh/lulubot/server/internal/mcp"
	"github.com/maskzh/lulubot/server/internal/protocol"
	rt "github.com/maskzh/lulubot/server/internal/runtime"
	"github.com/maskzh/lulubot/server/internal/secrets"
	"github.com/maskzh/lulubot/server/internal/store"
)

type auditRunner struct{}

func (auditRunner) Run(_ context.Context, spec rt.CommandSpec) (string, error) {
	if len(spec.Args) > 0 && spec.Args[0] == "get" {
		return `{"state":"finished"}`, nil
	}
	return "", nil
}

func (auditRunner) StartStream(context.Context, rt.CommandSpec) (rt.StreamProcess, error) {
	return nil, context.Canceled
}

func newAuditEngine(t *testing.T) (*Engine, *store.SQLStore) {
	t.Helper()
	root := t.TempDir()
	st := mustOpenTestStore(t, root)
	if err := st.Bootstrap(); err != nil {
		t.Fatalf("Bootstrap 失败: %v", err)
	}
	fakeHC := filepath.Join(root, "hc")
	if err := os.WriteFile(fakeHC, []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatalf("创建假 hc 失败: %v", err)
	}
	eng := New(st, Options{
		HomeDirectory:        root,
		Runtime:              rt.NewHerdrRuntime(rt.HerdrOptions{Runner: auditRunner{}, BundledHCPath: fakeHC, SessionName: "audit-test"}),
		DisableEventFollower: true,
		DisableScheduleLoop:  true,
		Secrets:              secrets.New(secrets.NewMemoryStore(nil), nil),
		AgentInstalledLookup: func(string) bool { return true },
	})
	if err := eng.Start(); err != nil {
		t.Fatalf("Engine Start 失败: %v", err)
	}
	t.Cleanup(eng.Stop)
	return eng, st
}

func TestAuditRegression_CreateLeadUsesBuiltinLuluAvatar(t *testing.T) {
	eng, _ := newAuditEngine(t)
	lead, err := eng.createLead(protocol.ExternalAgent{ID: "claude-code", Name: "Claude Code"})
	if err != nil {
		t.Fatalf("createLead 失败: %v", err)
	}
	if lead.Avatar == nil || *lead.Avatar != "builtin:lulu" {
		t.Fatalf("Lead 头像标识必须为 builtin:lulu，实际=%v", lead.Avatar)
	}
}

func TestAuditRegression_DefaultHCSessionNameMatchesSwift(t *testing.T) {
	t.Setenv(store.HomeEnvName, "")
	fakeHome := t.TempDir()
	defaultRoot := filepath.Join(fakeHome, store.DefaultRootFolderName)
	stDefault := mustOpenTestStore(t, defaultRoot)
	engDefault := New(stDefault, Options{
		HomeDirectory:        fakeHome,
		DisableEventFollower: true,
		DisableScheduleLoop:  true,
		Secrets:              secrets.New(secrets.NewMemoryStore(nil), nil),
		AgentInstalledLookup: func(string) bool { return true },
	})
	if got := engDefault.runtime.SessionName(); got != "lulubot" {
		t.Fatalf("默认 ~/.lulubot 且未设置 LULUBOT_HOME 时 HC_SESSION 应为 lulubot，实际=%q", got)
	}

	customRoot := filepath.Join(fakeHome, "custom-home")
	stCustom := mustOpenTestStore(t, customRoot)
	engCustom := New(stCustom, Options{
		HomeDirectory:        fakeHome,
		DisableEventFollower: true,
		DisableScheduleLoop:  true,
		Secrets:              secrets.New(secrets.NewMemoryStore(nil), nil),
		AgentInstalledLookup: func(string) bool { return true },
	})
	if got := engCustom.runtime.SessionName(); !strings.HasPrefix(got, "lulubot-") || len(got) != len("lulubot-")+8 {
		t.Fatalf("非默认数据目录应隔离为 lulubot-<8hex>，实际=%q", got)
	}
}

func TestAuditRegression_ComputeTaskDeltaOrderValidation(t *testing.T) {
	t1 := protocol.DispatchTask{ID: "t1", BotID: "b1", CreatedAt: protocol.NewTimestamp(time.Unix(100, 0).UTC())}
	t2 := protocol.DispatchTask{ID: "t2", BotID: "b1", CreatedAt: protocol.NewTimestamp(time.Unix(90, 0).UTC())}
	t3 := protocol.DispatchTask{ID: "t3", BotID: "b1", CreatedAt: protocol.NewTimestamp(time.Unix(80, 0).UTC())}
	t0 := protocol.DispatchTask{ID: "t0", BotID: "b1", CreatedAt: protocol.NewTimestamp(time.Unix(110, 0).UTC())}

	// 1. 头部插入新任务（t0）：客户端合并后顺序一致，应返回增量
	delta, ok := computeTaskDelta([]protocol.DispatchTask{t1, t2}, []protocol.DispatchTask{t0, t1, t2})
	if !ok || len(delta.Upserted) != 1 || delta.Upserted[0].ID != "t0" {
		t.Fatalf("头部新增任务应生成有效增量: ok=%v delta=%+v", ok, delta)
	}

	// 2. 删除顶部 t1 后，旧任务 t3 从底部滑入窗口：客户端应用增量会把 t3 置顶导致错序，必须返回 ok=false 退回全量
	if _, ok := computeTaskDelta([]protocol.DispatchTask{t1, t2}, []protocol.DispatchTask{t2, t3}); ok {
		t.Fatalf("旧任务从底部滑入窗口时 computeTaskDelta 必须返回 false 以退回全量推送")
	}
}

func TestAuditRegression_BlockedAlertTrackerAuthGraceAndPerTerminalDedup(t *testing.T) {
	tracker := newBlockedAlertTracker()
	base := time.Date(2026, 12, 15, 10, 0, 0, 0, time.UTC)
	sinceTS := protocol.NewTimestamp(base)
	msg1 := "Please login step 1"
	msg2 := "Please login step 2"
	authStatus := protocol.BotRuntimeStatus{
		State:       protocol.BotStateBlocked,
		StatusSince: &sinceTS,
		Blocked:     &protocol.BotBlockedPrompt{Kind: "auth", Message: &msg1},
	}

	// 宽限期内（t+10s）：返回剩余 20s，且抑制告警
	if delay := blockedRecheckDelay(authStatus, base.Add(10*time.Second)); delay != 20*time.Second {
		t.Fatalf("t+10s 剩余宽限应为 20s，实际=%v", delay)
	}
	if tracker.shouldAlert("bot-a", authStatus, false, base.Add(10*time.Second)) {
		t.Fatalf("30s 宽限期内不应触发 auth 阻塞告警")
	}

	// 宽限期满（t+30s）：不再返回复查延迟（防止无限轮询），首次触发告警
	if delay := blockedRecheckDelay(authStatus, base.Add(30*time.Second)); delay != 0 {
		t.Fatalf("30s 宽限期满后不应再排复查定时器，实际=%v", delay)
	}
	if !tracker.shouldAlert("bot-a", authStatus, false, base.Add(30*time.Second)) {
		t.Fatalf("30s 宽限期满后应触发一次 auth 阻塞告警")
	}

	// 同一终端持续阻塞且仅提示文案微调：按终端去重，不重复告警
	authStatus2 := authStatus
	authStatus2.Blocked = &protocol.BotBlockedPrompt{Kind: "auth", Message: &msg2}
	if tracker.shouldAlert("bot-a", authStatus2, false, base.Add(35*time.Second)) {
		t.Fatalf("同一终端持续阻塞时文案变化不应重复告警")
	}

	// 恢复 idle 后清除去重记录，再次进入阻塞可重新告警
	tracker.shouldAlert("bot-a", protocol.BotRuntimeStatus{State: protocol.BotStateIdle}, false, base.Add(40*time.Second))
	if !tracker.shouldAlert("bot-a", authStatus2, false, base.Add(45*time.Second)) {
		t.Fatalf("离开阻塞再进入后应允许重新告警")
	}
}

func TestAuditRegression_LoginShellFallbackDetectsAliasAgents(t *testing.T) {
	root := t.TempDir()
	st := mustOpenTestStore(t, root)
	if err := st.Bootstrap(); err != nil {
		t.Fatalf("Bootstrap 失败: %v", err)
	}
	ls := adapter.NewLoginShellWithProbe("/bin/zsh", func(_ context.Context, name string) bool {
		return name == "codex"
	})
	eng := New(st, Options{
		HomeDirectory:        root,
		DisableEventFollower: true,
		DisableScheduleLoop:  true,
		LoginShell:           ls,
		Secrets:              secrets.New(secrets.NewMemoryStore(nil), nil),
	})
	if err := eng.Start(); err != nil {
		t.Fatalf("Start 失败: %v", err)
	}
	defer eng.Stop()

	if !eng.isAgentInstalledRechecked(context.Background(), "codex") {
		t.Fatalf("LoginShell.Recheck 应识别别名/自定义 PATH 下的 codex")
	}
	deadline := time.Now().Add(2 * time.Second)
	found := false
	for time.Now().Before(deadline) {
		eng.doSync(func() {
			for _, id := range eng.installedAgentIDs {
				if id == "codex" {
					found = true
				}
			}
		})
		if found {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	if !found {
		t.Fatalf("后台 LoginShell 刷新后 installedAgentIDs 应包含 codex")
	}
}

func TestAuditRegression_HookCodexApplyPatchAndCommandArray(t *testing.T) {
	now := time.Date(2026, 12, 15, 11, 0, 0, 0, time.UTC)

	addRaw := map[string]any{
		"hook_event_name": "PreToolUse",
		"tool_name":       "apply_patch",
		"tool_input": map[string]any{
			"command": "*** Begin Patch\n*** Add File: src/new_file.go\n+package p\n*** End Patch",
		},
	}
	_ = now
	addInput, _ := addRaw["tool_input"].(map[string]any)
	act := normalizeHookAction(protocol.IntegrationCodex, "apply_patch", addInput)
	if act == nil || act.Kind != "writingFile" || act.Detail == nil || *act.Detail != "new_file.go" || !act.Step {
		t.Fatalf("apply_patch Add File 应映射为 writingFile new_file.go，实际=%+v", act)
	}

	cmdRaw := map[string]any{
		"hook_event_name": "PreToolUse",
		"tool_name":       "shell",
		"tool_input": map[string]any{
			"command": []any{"bash", "-lc", "go test ./..."},
		},
	}
	cmdInput, _ := cmdRaw["tool_input"].(map[string]any)
	act2 := normalizeHookAction(protocol.IntegrationCodex, "shell", cmdInput)
	if act2 == nil || act2.Kind != "runningCommand" || act2.Detail == nil || *act2.Detail != "bash -lc go test ./..." || !act2.Step {
		t.Fatalf("数组形态 command 应拼接为 runningCommand，实际=%+v", act2)
	}
}

func TestAuditRegression_TopicArchiveWholeSecondTimestamps(t *testing.T) {
	ts := protocol.NewTimestamp(time.Date(2026, 12, 15, 11, 22, 33, 456000000, time.UTC))
	tk := protocol.DispatchTask{
		ID:        "tk-topic-1",
		BotID:     "bot-1",
		BotName:   "Lulu",
		Prompt:    "你好",
		CreatedAt: ts,
		Status:    protocol.TaskStatusCompleted,
		Reply:     &protocol.TaskReply{Text: "回复", CreatedAt: ts},
	}
	jsonl := renderTopicJSONL(tk, "Lulu")
	if jsonl == "" {
		t.Fatalf("renderTopicJSONL 不应为空")
	}
	for _, line := range strings.Split(strings.TrimSpace(jsonl), "\n") {
		var obj map[string]any
		if err := json.Unmarshal([]byte(line), &obj); err != nil {
			t.Fatalf("解析话题行失败: %v", err)
		}
		tsStr, _ := obj["ts"].(string)
		if tsStr != "2026-12-15T11:22:33Z" {
			t.Fatalf("话题 JSONL 应使用整秒 ISO8601（兼容 Swift .iso8601），实际=%q", tsStr)
		}
	}
}

func TestAuditRegression_TopicArchiveSkipsSubagentWakePrompt(t *testing.T) {
	ts := protocol.NewTimestamp(time.Date(2026, 12, 15, 11, 22, 33, 0, time.UTC))
	sender := "bot-1"
	tk := protocol.DispatchTask{
		ID:          "tk-wake-topic",
		BotID:       "bot-1",
		BotName:     "Lulu",
		Prompt:      "异步编码子代理 `sub-1`（codex · cwd: /tmp/repo）已退出（exit=1）。",
		SenderBotID: &sender,
		CreatedAt:   ts,
		Status:      protocol.TaskStatusCompleted,
		Reply:       &protocol.TaskReply{Text: "父 Bot 正式回复", CreatedAt: ts},
	}
	jsonl := renderTopicJSONL(tk, "Lulu")
	if strings.Contains(jsonl, "异步编码子代理") {
		t.Fatalf("话题归档不应包含子代理内部唤醒提示词:\n%s", jsonl)
	}
	if !strings.Contains(jsonl, "父 Bot 正式回复") {
		t.Fatalf("话题归档应保留父 Bot 正式回复:\n%s", jsonl)
	}
}

func TestAuditRegression_LateFollowUpPostAndSecondReplyLinksSurfaces(t *testing.T) {
	eng, st := newAuditEngine(t)
	bot, err := eng.createLead(protocol.ExternalAgent{ID: "claude-code", Name: "Claude Code"})
	if err != nil {
		t.Fatalf("createLead 失败: %v", err)
	}

	now := time.Date(2026, 12, 15, 12, 0, 0, 0, time.UTC)
	taskID := "tk-fu-1"
	sf1ID := "sf-1"
	sf2ID := "sf-2"
	tk := protocol.DispatchTask{
		ID:        taskID,
		BotID:     bot.ID,
		BotName:   bot.Name,
		Prompt:    "原始提问",
		CreatedAt: protocol.NewTimestamp(now),
		Status:    protocol.TaskStatusRunning,
		FollowUps: []protocol.TaskFollowUp{
			{ID: "fu-1", Prompt: "补充一下", CreatedAt: protocol.NewTimestamp(now.Add(time.Second))},
		},
		Reply: &protocol.TaskReply{
			Text:       "第一次回复",
			CreatedAt:  protocol.NewTimestamp(now.Add(2 * time.Second)),
			SurfaceIDs: []string{sf1ID},
		},
		PostReplies: []protocol.TaskReply{},
		Steps:       []protocol.TaskStep{},
	}
	if err := st.UpsertTask(tk); err != nil {
		t.Fatalf("UpsertTask 失败: %v", err)
	}
	_ = st.UpsertSurface(protocol.BotSurface{
		ID: sf1ID, BotID: bot.ID, TaskID: &taskID, Mode: protocol.SurfaceModeInteractive, Status: protocol.SurfaceStatusActive,
		CreatedAt: protocol.NewTimestamp(now), UpdatedAt: protocol.NewTimestamp(now),
	})
	_ = st.UpsertSurface(protocol.BotSurface{
		ID: sf2ID, BotID: bot.ID, TaskID: &taskID, Mode: protocol.SurfaceModeInteractive, Status: protocol.SurfaceStatusActive,
		CreatedAt: protocol.NewTimestamp(now.Add(3 * time.Second)), UpdatedAt: protocol.NewTimestamp(now.Add(3 * time.Second)),
	})

	backend := &engineMCPBackend{eng: eng}
	caller := installTestThreadCaller(t, eng, bot.ID)
	// 1. 已有首次回复且存在 followUp 时，仍允许 post 追加过程消息
	if _, err := backend.Post(context.Background(), caller, taskID, "正在处理你的补充", ""); err != nil {
		t.Fatalf("追问阶段调用 post 应成功，实际报错: %v", err)
	}
	// 2. 再次 reply 应归档首次回复、按时间排序 PostReplies，并把新创建的 sf2 挂到新 Reply 上
	if _, err := backend.Reply(context.Background(), caller, taskID, "补充后的最终回复", "", boolPtr(false)); err != nil {
		t.Fatalf("追问阶段二次 reply 应成功，实际报错: %v", err)
	}

	var got protocol.DispatchTask
	for _, item := range st.LoadTasks() {
		if item.ID == taskID {
			got = item
			break
		}
	}
	if got.Reply == nil || got.Reply.Text != "补充后的最终回复" {
		t.Fatalf("二次 reply 未更新主回复: %+v", got.Reply)
	}
	if len(got.Reply.SurfaceIDs) != 1 || got.Reply.SurfaceIDs[0] != sf2ID {
		t.Fatalf("二次 reply 应仅关联新卡片 sf-2，实际=%v", got.Reply.SurfaceIDs)
	}
	if len(got.PostReplies) != 2 {
		t.Fatalf("PostReplies 应包含原首次回复与追问过程消息，实际=%+v", got.PostReplies)
	}
}

func TestAuditRegression_AttachmentOnlyDisplayPromptAndUploadSlashAndEmoji(t *testing.T) {
	eng, st := newAuditEngine(t)
	bot, err := eng.createLead(protocol.ExternalAgent{ID: "claude-code", Name: "Claude Code"})
	if err != nil {
		t.Fatalf("createLead 失败: %v", err)
	}

	// 1. 纯附件消息不应把内部回退 prompt 覆盖写入 displayPrompt
	imgPath := filepath.Join(t.TempDir(), "pic.png")
	if err := os.WriteFile(imgPath, []byte("png"), 0o644); err != nil {
		t.Fatalf("写临时图片失败: %v", err)
	}
	att := &protocol.MessageAttachments{
		ScreenshotPath: &imgPath,
	}
	if err := eng.dispatchUserMessage(bot.ID, bot, "请分析附带的图片或内容并给出简明结论。", "", nil, att, false); err != nil {
		t.Fatalf("dispatchUserMessage 失败: %v", err)
	}
	tasks := st.LoadTasks()
	if len(tasks) == 0 || tasks[0].DisplayPrompt == nil || *tasks[0].DisplayPrompt != "" {
		t.Fatalf("纯附件消息的 DisplayPrompt 应保持空串，实际=%+v", tasks[0].DisplayPrompt)
	}

	// 2. uploadFile name="/" 应返回 invalid_params
	upReply := eng.handleUploadFile(protocol.UploadFileParams{
		UploadID: "u1",
		Name:     "/",
		Offset:   0,
		Data:     []byte("x"),
		IsLast:   true,
	})
	if upReply.Kind != protocol.ReplyKindFailure || upReply.Error == nil || upReply.Error.Code != protocol.ErrCodeInvalidParams {
		t.Fatalf("uploadFile name=/ 应返回 invalid_params，实际=%+v", upReply)
	}

	// 3. Emoji 头像校验与 bot_list 阻塞态文案
	backend := &engineMCPBackend{eng: eng}
	caller := installTestThreadCaller(t, eng, bot.ID)
	badAvatar := "abc"
	if _, err := backend.UpdateProfile(context.Background(), caller, mcp.ProfileUpdateParams{Avatar: &badAvatar}); err == nil {
		t.Fatalf("非 emoji 普通 ASCII 文本不应通过头像校验")
	}
	goodAvatar := "🦊"
	if _, err := backend.UpdateProfile(context.Background(), caller, mcp.ProfileUpdateParams{Avatar: &goodAvatar}); err != nil {
		t.Fatalf("合法 emoji 头像应通过校验，实际报错: %v", err)
	}
	if got := botStateTitle(protocol.BotStateBlocked); got != "等待确认" {
		t.Fatalf("bot_list 阻塞态文案应为 等待确认，实际=%q", got)
	}
}
