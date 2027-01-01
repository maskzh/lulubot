package engine

import (
	"context"
	"strings"
	"testing"
	"unicode/utf8"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// TestProjectSnapshotListsRecentlyEndedThreads 已结束会话按结果标签出现在态势快照里，且遵守「成员只看自己的会话」。
func TestProjectSnapshotListsRecentlyEndedThreads(t *testing.T) {
	e, st := newAuditEngine(t)
	lead, err := e.createLead(protocol.BuiltinAgents()[0])
	if err != nil {
		t.Fatal(err)
	}
	member, err := e.createBotRecordSpec(botCreateSpec{Name: "成员", AgentID: lead.AgentID})
	if err != nil {
		t.Fatal(err)
	}
	project := protocol.Project{ID: "prj-ended", Name: "ended", LeadBotID: lead.ID, MemberBotIDs: []string{member.ID}, Status: protocol.ProjectStatusActive}
	if err := st.EnsureProjectDirs(project); err != nil {
		t.Fatal(err)
	}
	if err := st.UpsertProject(project); err != nil {
		t.Fatal(err)
	}
	var doneThread, abortedThread, openThread protocol.Thread
	e.doSync(func() {
		e.reloadProjectsLocked(false)
		doneThread, err = e.createThreadRecordLocked(lead, "做完的会话", protocol.ThreadKindUser, nil, nil, &project.ID, nil)
		if err == nil {
			abortedThread, err = e.createThreadRecordLocked(member, "中途关掉的会话", protocol.ThreadKindUser, nil, nil, &project.ID, nil)
		}
		if err == nil {
			openThread, err = e.createThreadRecordLocked(member, "还开着的会话", protocol.ThreadKindUser, nil, nil, &project.ID, nil)
		}
		for _, task := range []protocol.DispatchTask{
			{ID: "t-done", Status: protocol.TaskStatusCompleted, ThreadID: doneThread.ID, BotID: lead.ID},
			{ID: "t-abort", Status: protocol.TaskStatusRunning, ThreadID: abortedThread.ID, BotID: member.ID},
		} {
			if err == nil {
				err = e.upsertTaskLocked(task)
			}
		}
	})
	if err != nil {
		t.Fatal(err)
	}
	for _, id := range []string{doneThread.ID, abortedThread.ID} {
		if _, err := e.closeThread(id); err != nil {
			t.Fatal(err)
		}
	}
	snapshot := func(viewer protocol.Bot) (out string) {
		e.doSync(func() {
			out = e.projectBoardSnapshotSectionLocked(project, viewer, protocol.DispatchTask{}, nil, nil, nil, e.clock().UTC())
		})
		return
	}

	leadView := snapshot(lead)
	for _, want := range []string{"最近已结束", "[已完成] 做完的会话", "[已中止] 中途关掉的会话", "还开着的会话", "开放会话 1"} {
		if !strings.Contains(leadView, want) {
			t.Fatalf("Lead 快照缺少 %q:\n%s", want, leadView)
		}
	}
	memberView := snapshot(member)
	if !strings.Contains(memberView, "[已中止] 中途关掉的会话") || strings.Contains(memberView, "做完的会话") {
		t.Fatalf("成员只应看到自己已结束的会话:\n%s", memberView)
	}

	// 重开后回到开放区，不再出现在已结束里
	if _, err := e.reopenThread(abortedThread.ID); err != nil {
		t.Fatal(err)
	}
	if view := snapshot(lead); strings.Contains(view, "[已中止]") || !strings.Contains(view, "开放会话 2") {
		t.Fatalf("重开后应回到开放区:\n%s", view)
	}
	_ = openThread
}

// TestBoardSnapshotToolListsEndedThreadsAndLabels board_snapshot 工具路径同样带「最近已结束」，并覆盖失败与空会话标签。
func TestBoardSnapshotToolListsEndedThreadsAndLabels(t *testing.T) {
	eng, _, lead, _, project, leadThread, _, _ := b2SetupProject(t)
	var failedThread, emptyThread protocol.Thread
	var err error
	eng.doSync(func() {
		failedThread, err = eng.createThreadRecordLocked(lead, "失败的会话", protocol.ThreadKindUser, nil, nil, &project.ID, nil)
		if err == nil {
			emptyThread, err = eng.createThreadRecordLocked(lead, "空会话", protocol.ThreadKindUser, nil, nil, &project.ID, nil)
		}
		if err == nil {
			err = eng.upsertTaskLocked(protocol.DispatchTask{ID: "t-failed", Status: protocol.TaskStatusFailed, ThreadID: failedThread.ID, BotID: lead.ID})
		}
	})
	if err != nil {
		t.Fatal(err)
	}
	for _, id := range []string{failedThread.ID, emptyThread.ID} {
		if _, err := eng.closeThread(id); err != nil {
			t.Fatal(err)
		}
	}
	caller := installCallerOnThread(t, eng, lead.ID, leadThread.ID)
	out, err := (&engineMCPBackend{eng: eng}).BoardSnapshot(context.Background(), caller)
	if err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{"最近已结束", "[失败] 失败的会话", "[已关闭] 空会话"} {
		if !strings.Contains(out, want) {
			t.Fatalf("board_snapshot 缺少 %q:\n%s", want, out)
		}
	}
}

// TestRenderSnapshotEndedSectionOrderAndBudget 「最近已结束」排在协作要点之后，首行放不下时整段省略且不留孤立标题。
func TestRenderSnapshotEndedSectionOrderAndBudget(t *testing.T) {
	threads := []projectBoardThreadLine{{line: "- [空闲] 开放会话｜成员｜id｜刚刚"}}
	notes := []string{"- [note] 要点"}
	ended := []string{"- [已完成] 做完的会话｜成员｜id｜刚刚"}
	full := renderProjectSnapshotBody("标题", threads, notes, 1, projectSnapshotRenderConfig{NoteLimit: 5, EndedLines: ended})
	if strings.Index(full, projectBoardSnapshotNotesHeader) > strings.Index(full, projectBoardSnapshotEndedHeader) || !strings.Contains(full, projectBoardSnapshotEndedHeader) {
		t.Fatalf("已结束应排在协作要点之后:\n%s", full)
	}
	// 预算只够「标题 + 开放会话 + 协作要点」，放不下已结束首行时整段省略
	tight := utf8.RuneCountInString(renderProjectSnapshotBody("标题", threads, notes, 1, projectSnapshotRenderConfig{NoteLimit: 5}))
	cut := renderProjectSnapshotBody("标题", threads, notes, 1, projectSnapshotRenderConfig{NoteLimit: 5, EndedLines: ended, MaxRunes: tight + utf8.RuneCountInString(projectBoardSnapshotEndedHeader) + 2})
	if strings.Contains(cut, projectBoardSnapshotEndedHeader) {
		t.Fatalf("首行放不下时不应输出孤立的已结束标题:\n%s", cut)
	}
}
