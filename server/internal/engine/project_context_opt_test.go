package engine_test

import (
	"strings"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

// boardSectionFromMessage 从投递给 Agent 的消息中截取 <board> / <board_snapshot> 片段，便于断言注入内容。
func boardSectionFromMessage(msg string) string {
	start := strings.Index(msg, "<board")
	if start < 0 {
		return ""
	}
	rest := msg[start:]
	closing := "</board>"
	if strings.HasPrefix(rest, "<board_snapshot") {
		closing = "</board_snapshot>"
	}
	endRel := strings.Index(rest, closing)
	if endRel < 0 {
		return rest
	}
	return rest[:endRel+len(closing)]
}

func TestProjectBoardFirstRoundSnapshotAndIncrementalFilter(t *testing.T) {
	h := newShortTestHarness(t)
	c := h.dialUnix(protocol.ClientKindTool)
	lead := enableAllToolGroups(c, *c.call(protocol.MethodCreateLead, map[string]any{"agent": protocol.BuiltinAgents()[0]}).Bot)
	ownerA := createNamedBot(t, h, c, lead, "OwnerA")
	ownerB := createNamedBot(t, h, c, lead, "OwnerB")
	project := createProjectRPC(t, c, "上下文优化项目", nil, lead.ID)
	inviteProjectRPC(t, c, project.ID, ownerA.ID)
	inviteProjectRPC(t, c, project.ID, ownerB.ID)

	threadA := createProjectThread(t, c, ownerA.ID, "甲话题", &project.ID, nil)
	threadB := createProjectThread(t, c, ownerB.ID, "乙话题", &project.ID, nil)

	// 成员视角首轮：只暴露自身开放话题，且快照不包含用户普通聊天原句
	startThreadTask(t, h, c, threadA.ID, "甲的普通聊天原句")
	msgsA := threadMessages(h, h.runner, threadA.ID)
	snapshotA := boardSectionFromMessage(msgsA[len(msgsA)-1])
	if snapshotA == "" || !strings.Contains(snapshotA, `<board_snapshot root="`+project.ID+`"`) {
		t.Fatalf("新项目话题冷启动应注入 <board_snapshot root=项目 ID> 态势快照:\n%s", msgsA[len(msgsA)-1])
	}
	if !strings.Contains(snapshotA, "甲话题") {
		t.Fatalf("成员首轮态势应包含本人开放话题:\n%s", snapshotA)
	}
	if strings.Contains(snapshotA, "乙话题") {
		t.Fatalf("成员首轮态势不得泄露其他成员话题:\n%s", snapshotA)
	}
	if strings.Contains(snapshotA, "甲的普通聊天原句") {
		t.Fatalf("首轮态势不应包含用户普通聊天原句:\n%s", snapshotA)
	}

	startThreadTask(t, h, c, threadB.ID, "乙的普通聊天原句")
	// 成员写入一条显式 board_post note，作为最近协作要点
	if r := mcpCallInThread(t, h, c, ownerA.ID, threadA.ID, "board_post", map[string]any{"text": "协作要点：统一架构拍板"}); r.Error != nil {
		t.Fatalf("board_post 写协作要点失败: %+v", r)
	}

	// Lead 新项目话题首轮：看到全部开放话题 + 最近 note，不包含任何用户 root 原句
	leadThread := createProjectThread(t, c, lead.ID, "总管话题", &project.ID, nil)
	startThreadTask(t, h, c, leadThread.ID, "总管首轮")
	waitUntil(t, 2*time.Second, "首轮已读水位推进", func() bool {
		return boardState(t, h, project.ID).ReadSeqByThread[leadThread.ID] > 0
	})
	msgsLead := threadMessages(h, h.runner, leadThread.ID)
	snapshotLead := boardSectionFromMessage(msgsLead[0])
	if !strings.Contains(snapshotLead, "项目态势快照") {
		t.Fatalf("首轮快照格式不符:\n%s", snapshotLead)
	}
	for _, want := range []string{"甲话题", "乙话题", "总管话题", "协作要点：统一架构拍板"} {
		if !strings.Contains(snapshotLead, want) {
			t.Fatalf("Lead 首轮态势缺少 %q:\n%s", want, snapshotLead)
		}
	}
	for _, forbidden := range []string{"甲的普通聊天原句", "乙的普通聊天原句", "总管首轮", "<omitted"} {
		if strings.Contains(snapshotLead, forbidden) {
			t.Fatalf("Lead 首轮态势不应包含 %q:\n%s", forbidden, snapshotLead)
		}
	}
	if len([]rune(snapshotLead)) > 4000 {
		t.Fatalf("态势快照超出字符预算: %d", len([]rune(snapshotLead)))
	}

	// 完成首轮任务后进入后续增量：无关话题 root 被过滤，高信号协作事件实时到达
	leadTask, ok := runningTaskOnThread(h, leadThread.ID)
	if !ok {
		t.Fatalf("未找到 Lead 首轮运行中任务")
	}
	if r := mcpCallInThread(t, h, c, lead.ID, leadThread.ID, "reply", map[string]any{"task_id": leadTask.ID, "text": "首轮完成"}); r.Error != nil {
		t.Fatalf("首轮 reply 失败: %+v", r)
	}
	now := protocol.NewTimestamp(time.Now().UTC())
	if _, _, err := h.store.AppendBoardEntry(project.ID, store.BoardEntry{
		Timestamp: now, Kind: store.BoardEntryKindRoot, TaskID: "task-other-root", FromBotID: protocol.BoardUserActorID,
		FromName: "用户", FromThreadID: threadB.ID, TargetBotID: ownerB.ID, TargetName: ownerB.Name,
		TargetThreadID: threadB.ID, Text: "无关用户短句不应刷屏", DedupKey: "test:other-root",
	}); err != nil {
		t.Fatalf("写入无关 root 失败: %v", err)
	}
	if _, _, err := h.store.AppendBoardEntry(project.ID, store.BoardEntry{
		Timestamp: now, Kind: store.BoardEntryKindNote, TaskID: "task-note", FromBotID: ownerA.ID, FromName: ownerA.Name,
		FromThreadID: threadA.ID, Text: "增量协作要点", DedupKey: "test:incremental-note",
	}); err != nil {
		t.Fatalf("写入增量 note 失败: %v", err)
	}
	if _, _, err := h.store.AppendBoardEntry(project.ID, store.BoardEntry{
		Timestamp: now, Kind: store.BoardEntryKindDispatch, TaskID: "task-dispatch", FromBotID: ownerA.ID, FromName: ownerA.Name,
		FromThreadID: threadA.ID, TargetBotID: lead.ID, TargetName: lead.Name, TargetThreadID: leadThread.ID,
		Text: "增量派单要点", DedupKey: "test:incremental-dispatch",
	}); err != nil {
		t.Fatalf("写入增量 dispatch 失败: %v", err)
	}
	if r := c.call(protocol.MethodDispatchUserMessage, map[string]any{"threadId": leadThread.ID, "prompt": "第二轮推进", "displayPrompt": "第二轮推进"}); r.Kind != protocol.ReplyKindOK {
		t.Fatalf("投递第二轮消息失败: %+v", r)
	}
	waitUntil(t, 2*time.Second, "Lead 话题收到第二轮消息", func() bool {
		return len(threadMessages(h, h.runner, leadThread.ID)) >= 2
	})
	msgsLead = threadMessages(h, h.runner, leadThread.ID)
	incremental := boardSectionFromMessage(msgsLead[len(msgsLead)-1])
	if incremental == "" {
		t.Fatalf("后续增量应注入 <board>:\n%s", msgsLead[len(msgsLead)-1])
	}
	for _, want := range []string{"增量协作要点", "增量派单要点"} {
		if !strings.Contains(incremental, want) {
			t.Fatalf("后续增量缺少高信号事件 %q:\n%s", want, incremental)
		}
	}
	if strings.Contains(incremental, "无关用户短句不应刷屏") {
		t.Fatalf("后续增量不应包含其他话题的 root 用户短句:\n%s", incremental)
	}
}
