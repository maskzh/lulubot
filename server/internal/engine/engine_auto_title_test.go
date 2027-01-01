package engine

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/maskzh/lulubot/server/internal/adapter"
	"github.com/maskzh/lulubot/server/internal/mcp"
	"github.com/maskzh/lulubot/server/internal/protocol"
)

// loadThreadByID 从持久化存储读取指定话题。
func loadThreadByID(t *testing.T, st interface{ LoadThreads() []protocol.Thread }, threadID string) protocol.Thread {
	t.Helper()
	for _, th := range st.LoadThreads() {
		if th.ID == threadID {
			return th
		}
	}
	t.Fatalf("未找到话题 %s", threadID)
	return protocol.Thread{}
}

// installCallerOnThread 为指定话题写入运行中的执行意图并构造合法的 MCP 调用方。
func installCallerOnThread(t *testing.T, e *Engine, botID, threadID string) mcp.Caller {
	t.Helper()
	var caller mcp.Caller
	ok := e.doSync(func() {
		bot, found := e.findBotLocked(botID)
		if !found {
			return
		}
		th, _, found := e.findThreadLocked(threadID)
		if !found {
			return
		}
		gen := th.Generation + 1
		name := protocol.ThreadTerminalName(th.ID, gen)
		if _, _, err := e.mutateThreadLocked(th.ID, func(cur *protocol.Thread) bool {
			cur.Generation = gen
			cur.Run = &protocol.ThreadRun{Generation: gen, TerminalName: name, State: protocol.ThreadRunRunning}
			return true
		}); err != nil {
			t.Fatalf("写入测试执行意图失败: %v", err)
		}
		caller = mcp.Caller{Bot: bot, ThreadID: th.ID, TerminalName: name, Generation: gen}
	})
	if !ok || caller.ThreadID == "" {
		t.Fatalf("安装调用方失败")
	}
	return caller
}

// createRunningTask 写入一条进行中的任务供 reply 测试使用。
func createRunningTask(t *testing.T, e *Engine, bot protocol.Bot, threadID, taskID string) {
	t.Helper()
	dp := "原始需求"
	task := protocol.DispatchTask{
		ID:            taskID,
		BotID:         bot.ID,
		BotName:       bot.Name,
		Prompt:        dp,
		DisplayPrompt: &dp,
		ThreadID:      threadID,
		CreatedAt:     protocol.NowTimestamp(),
		Status:        protocol.TaskStatusRunning,
		FollowUps:     []protocol.TaskFollowUp{},
		PostReplies:   []protocol.TaskReply{},
		Steps:         []protocol.TaskStep{},
	}
	if err := e.store.UpsertTask(task); err != nil {
		t.Fatalf("写入任务失败: %v", err)
	}
}

func TestAutoThreadTitle_CreateThreadDefaults(t *testing.T) {
	e, st := newAuditEngine(t)
	bot, err := e.createLead(protocol.ExternalAgent{ID: "claude-code", Name: "Claude Code"})
	if err != nil {
		t.Fatal(err)
	}
	def := loadThreadByID(t, st, bot.ID)
	if def.TitleAuto || def.Title != bot.Name {
		t.Fatalf("默认话题不应启用自动标题: %+v", def)
	}
	auto, err := e.createThread(bot.ID, "", nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	if !auto.TitleAuto || auto.Title != defaultUserThreadTitle {
		t.Fatalf("未传标题的新话题应启用自动标题: %+v", auto)
	}
	custom, err := e.createThread(bot.ID, "自定义标题", nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	if custom.TitleAuto || custom.Title != "自定义标题" {
		t.Fatalf("显式传标题的新话题不应启用自动标题: %+v", custom)
	}
}

func TestAutoThreadTitle_FirstPromptPlaceholder(t *testing.T) {
	e, st := newAuditEngine(t)
	bot, err := e.createLead(protocol.ExternalAgent{ID: "claude-code", Name: "Claude Code"})
	if err != nil {
		t.Fatal(err)
	}
	th, err := e.createThread(bot.ID, "", nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	if err := e.dispatchUserMessage(th.ID, bot, "第一行内容\n  第二行内容   很长很长很长很长很长很长", " @截图.png\n第一行内容\n  第二行内容   很长很长很长很长很长很长", nil, nil, false); err != nil {
		t.Fatalf("dispatchUserMessage 失败: %v", err)
	}
	got := loadThreadByID(t, st, th.ID)
	if !got.TitleAuto {
		t.Fatalf("占位标题应保持可升级状态: %+v", got)
	}
	want := "第一行内容 第二行内容 很长很长很长…"
	if got.Title != want {
		t.Fatalf("占位标题不符: got=%q want=%q", got.Title, want)
	}
}

func TestAutoThreadTitle_FirstPromptBlankKeepsDefault(t *testing.T) {
	e, st := newAuditEngine(t)
	bot, err := e.createLead(protocol.ExternalAgent{ID: "claude-code", Name: "Claude Code"})
	if err != nil {
		t.Fatal(err)
	}
	th, err := e.createThread(bot.ID, "", nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	_ = e.dispatchUserMessage(th.ID, bot, "   \n\t  ", "   \n\t  ", nil, nil, false)
	got := loadThreadByID(t, st, th.ID)
	if got.Title != defaultUserThreadTitle || !got.TitleAuto {
		t.Fatalf("纯空白消息不应改写标题: %+v", got)
	}
}

func TestAutoThreadTitle_ManualRenameAndCustomTitleNeverOverwritten(t *testing.T) {
	e, st := newAuditEngine(t)
	bot, err := e.createLead(protocol.ExternalAgent{ID: "claude-code", Name: "Claude Code"})
	if err != nil {
		t.Fatal(err)
	}
	custom, err := e.createThread(bot.ID, "手工建题", nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	_ = e.dispatchUserMessage(custom.ID, bot, "新的内容", "新的内容", nil, nil, false)
	e.upgradeAutoThreadTitle(custom.ID, "reply 标题", autoTitleReplyMaxRunes)
	if got := loadThreadByID(t, st, custom.ID); got.Title != "手工建题" || got.TitleAuto {
		t.Fatalf("自定义标题话题不应被覆盖: %+v", got)
	}

	th, err := e.createThread(bot.ID, "", nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := e.renameThread(th.ID, "手工重命名"); err != nil {
		t.Fatal(err)
	}
	_ = e.dispatchUserMessage(th.ID, bot, "新的内容", "新的内容", nil, nil, false)
	e.upgradeAutoThreadTitle(th.ID, "reply 标题", autoTitleReplyMaxRunes)
	if got := loadThreadByID(t, st, th.ID); got.Title != "手工重命名" || got.TitleAuto {
		t.Fatalf("手工重命名话题不应被覆盖: %+v", got)
	}
}

func TestAutoThreadTitle_DefaultThreadNeverRenamed(t *testing.T) {
	e, st := newAuditEngine(t)
	bot, err := e.createLead(protocol.ExternalAgent{ID: "claude-code", Name: "Claude Code"})
	if err != nil {
		t.Fatal(err)
	}
	// 即使旧数据默认话题标题异常为「新话题」，也不允许自动改名。
	e.doSync(func() {
		_, _, _ = e.mutateThreadLocked(bot.ID, func(cur *protocol.Thread) bool {
			cur.Title = defaultUserThreadTitle
			cur.TitleAuto = true
			return true
		})
	})
	_ = e.dispatchUserMessage(bot.ID, bot, "默认话题消息", "默认话题消息", nil, nil, false)
	e.upgradeAutoThreadTitle(bot.ID, "reply 标题", autoTitleReplyMaxRunes)
	got := loadThreadByID(t, st, bot.ID)
	if got.Title != defaultUserThreadTitle {
		t.Fatalf("默认话题不应被自动改名: %+v", got)
	}
	if canAutoTitleThread(got) {
		t.Fatalf("默认话题不应满足自动标题条件")
	}
}

func TestAutoThreadTitle_BoardPostDoesNotChangeTitle(t *testing.T) {
	e, st := newAuditEngine(t)
	lead, err := e.createLead(protocol.ExternalAgent{ID: "claude-code", Name: "Claude Code"})
	if err != nil {
		t.Fatal(err)
	}
	created, err := e.createProject(createProjectParams{Name: "自动标题项目", LeadBotID: &lead.ID})
	if err != nil {
		t.Fatal(err)
	}
	projectID := created.Project.ID
	th, err := e.createThread(lead.ID, "", nil, &projectID)
	if err != nil {
		t.Fatal(err)
	}
	caller := installCallerOnThread(t, e, lead.ID, th.ID)
	backend := &engineMCPBackend{eng: e}
	if _, err := backend.BoardPost(context.Background(), caller, "建卡说明"); err != nil {
		t.Fatalf("BoardPost 失败: %v", err)
	}
	got := loadThreadByID(t, st, th.ID)
	if got.Title != defaultUserThreadTitle || !got.TitleAuto {
		t.Fatalf("board_post 不应再升级或锁定话题标题: %+v", got)
	}
}

func TestAutoThreadTitle_ReplyTitleUpgradesAndLocks(t *testing.T) {
	e, st := newAuditEngine(t)
	bot, err := e.createLead(protocol.ExternalAgent{ID: "claude-code", Name: "Claude Code"})
	if err != nil {
		t.Fatal(err)
	}
	th, err := e.createThread(bot.ID, "", nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	caller := installCallerOnThread(t, e, bot.ID, th.ID)
	backend := &engineMCPBackend{eng: e}

	createRunningTask(t, e, bot, th.ID, "task-auto-1")
	if _, err := backend.Reply(context.Background(), caller, "task-auto-1", "结论一", "  整理\n发布清单  ", closePtr(false)); err != nil {
		t.Fatalf("Reply 失败: %v", err)
	}
	got := loadThreadByID(t, st, th.ID)
	if got.Title != "整理 发布清单" || got.TitleAuto {
		t.Fatalf("reply 标题应升级并锁定: %+v", got)
	}

	createRunningTask(t, e, bot, th.ID, "task-auto-2")
	if _, err := backend.Reply(context.Background(), caller, "task-auto-2", "结论二", "不应覆盖", closePtr(false)); err != nil {
		t.Fatalf("第二次 Reply 失败: %v", err)
	}
	if again := loadThreadByID(t, st, th.ID); again.Title != "整理 发布清单" {
		t.Fatalf("锁定后不应被再次覆盖: %+v", again)
	}

	long, err := e.createThread(bot.ID, "", nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	longCaller := installCallerOnThread(t, e, bot.ID, long.ID)
	createRunningTask(t, e, bot, long.ID, "task-auto-3")
	if _, err := backend.Reply(context.Background(), longCaller, "task-auto-3", "结论", strings.Repeat("长", 30), closePtr(false)); err != nil {
		t.Fatalf("Reply 长标题失败: %v", err)
	}
	if gotLong := loadThreadByID(t, st, long.ID); len([]rune(gotLong.Title)) != autoTitleReplyMaxRunes+1 || !strings.HasSuffix(gotLong.Title, "…") {
		t.Fatalf("reply 标题应截断到 %d 字: %q", autoTitleReplyMaxRunes, gotLong.Title)
	}
}

func TestAutoThreadTitle_ClaudeAiTitleFallback(t *testing.T) {
	e, st := newAuditEngine(t)
	bot, err := e.createLead(protocol.ExternalAgent{ID: "claude-code", Name: "Claude Code", Integration: protocol.IntegrationClaudeCode})
	if err != nil {
		t.Fatal(err)
	}
	th, err := e.createThread(bot.ID, "", nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	// 写入 Claude Code 绑定会话，并替换项目根目录保证测试隔离。
	e.doSync(func() {
		_, _, _ = e.mutateThreadLocked(th.ID, func(cur *protocol.Thread) bool {
			cur.Session = protocol.ThreadSession{
				Integration: string(protocol.IntegrationClaudeCode),
				ExternalID:  "sess-auto-1",
				State:       protocol.ThreadSessionBound,
			}
			return true
		})
	})
	dir := t.TempDir()
	oldRoot := claudeProjectsRoot
	claudeProjectsRoot = func() string { return dir }
	t.Cleanup(func() { claudeProjectsRoot = oldRoot })

	projectDir := filepath.Join(dir, encodeClaudeProjectDir(adapter.ThreadCWD(th, protocol.IntegrationClaudeCode)))
	if err := os.MkdirAll(projectDir, 0o755); err != nil {
		t.Fatal(err)
	}
	jsonl := strings.Join([]string{
		`{"type":"user","message":"hello"}`,
		`{"type":"ai-title","aiTitle":"初步标题","sessionId":"sess-auto-1"}`,
		strings.Repeat("x", 200000),
		`{"type":"ai-title","aiTitle":"最终自动标题","sessionId":"sess-auto-1"}`,
		``,
	}, "\n")
	if err := os.WriteFile(filepath.Join(projectDir, "sess-auto-1.jsonl"), []byte(jsonl), 0o644); err != nil {
		t.Fatal(err)
	}

	caller := installCallerOnThread(t, e, bot.ID, th.ID)
	backend := &engineMCPBackend{eng: e}
	createRunningTask(t, e, bot, th.ID, "task-claude-1")
	if _, err := backend.Reply(context.Background(), caller, "task-claude-1", "结论", "", closePtr(false)); err != nil {
		t.Fatalf("Reply 失败: %v", err)
	}
	got := loadThreadByID(t, st, th.ID)
	if got.Title != "最终自动标题" || got.TitleAuto {
		t.Fatalf("应从 Claude ai-title 升级并锁定: %+v", got)
	}

	// 文件缺失或内容损坏时静默忽略，保持原标题不变。
	th2, err := e.createThread(bot.ID, "", nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	e.doSync(func() {
		_, _, _ = e.mutateThreadLocked(th2.ID, func(cur *protocol.Thread) bool {
			cur.Session = protocol.ThreadSession{
				Integration: string(protocol.IntegrationClaudeCode),
				ExternalID:  "sess-missing",
				State:       protocol.ThreadSessionBound,
			}
			return true
		})
	})
	caller2 := installCallerOnThread(t, e, bot.ID, th2.ID)
	createRunningTask(t, e, bot, th2.ID, "task-claude-2")
	if _, err := backend.Reply(context.Background(), caller2, "task-claude-2", "结论", "", closePtr(false)); err != nil {
		t.Fatalf("Reply 缺文件失败: %v", err)
	}
	if got2 := loadThreadByID(t, st, th2.ID); got2.Title != defaultUserThreadTitle || !got2.TitleAuto {
		t.Fatalf("缺少 ai-title 文件时应保持原标题: %+v", got2)
	}
}

func TestAutoThreadTitle_DefaultTitleCompat(t *testing.T) {
	if defaultUserThreadTitle != "新会话" {
		t.Fatalf("新建会话默认标题应为「新会话」，实际 %q", defaultUserThreadTitle)
	}
	if !isDefaultUserThreadTitle("新会话") || !isDefaultUserThreadTitle("新话题") {
		t.Fatalf("isDefaultUserThreadTitle 应同时兼容「新会话」与旧值「新话题」")
	}
	if isDefaultUserThreadTitle("自定义标题") {
		t.Fatalf("非默认标题不应被判定为默认占位标题")
	}

	e, st := newAuditEngine(t)
	bot, err := e.createLead(protocol.ExternalAgent{ID: "claude-code", Name: "Claude Code"})
	if err != nil {
		t.Fatal(err)
	}
	fresh, err := e.createThread(bot.ID, "", nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	if fresh.Title != "新会话" || !fresh.TitleAuto {
		t.Fatalf("新建会话默认标题应为「新会话」且启用自动标题: %+v", fresh)
	}

	// 模拟存量会话：标题仍是旧默认值「新话题」且 TitleAuto=false，发首条消息后仍应自动命名。
	legacy, err := e.createThread(bot.ID, "", nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	e.doSync(func() {
		_, _, _ = e.mutateThreadLocked(legacy.ID, func(cur *protocol.Thread) bool {
			cur.Title = "新话题"
			cur.TitleAuto = false
			return true
		})
	})
	if err := e.dispatchUserMessage(legacy.ID, bot, "存量会话自动命名验证", "存量会话自动命名验证", nil, nil, false); err != nil {
		t.Fatalf("dispatchUserMessage 失败: %v", err)
	}
	got := loadThreadByID(t, st, legacy.ID)
	if got.Title != "存量会话自动命名验证" || !got.TitleAuto {
		t.Fatalf("旧默认标题会话发首条消息后应自动命名: %+v", got)
	}
}
