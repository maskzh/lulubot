package group

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
)

type groupFixture struct {
	root  string
	store *store.FileStore
	svc   *Service
	alice protocol.Bot
	bob   protocol.Bot
	carol protocol.Bot
}

func newGroupFixture(t *testing.T) groupFixture {
	t.Helper()
	root := t.TempDir()
	st := store.NewFileStore(root)
	if err := st.Bootstrap(); err != nil {
		t.Fatalf("Bootstrap 失败: %v", err)
	}
	makeBot := func(id, name string) protocol.Bot {
		ws := filepath.Join(root, "bots", name)
		if err := os.MkdirAll(ws, 0o755); err != nil {
			t.Fatalf("创建 Bot 工作目录失败: %v", err)
		}
		b := protocol.Bot{
			ID:                 id,
			Name:               name,
			AgentID:            "agy",
			WorkspacePath:      ws,
			HerdrSessionName:   "bot-" + strings.ToLower(name),
			MemoryNamespace:    "bot-" + strings.ToLower(name),
			EnabledMCPs:        []string{},
			EnabledSkills:      []string{},
			CreatedAt:          protocol.NowTimestamp(),
			IMChannels:         []protocol.IMChannelConfig{},
			DisabledToolGroups: []string{},
		}
		if err := st.UpsertBot(b); err != nil {
			t.Fatalf("写入 Bot 失败: %v", err)
		}
		return b
	}
	return groupFixture{
		root:  root,
		store: st,
		svc:   NewService(st),
		alice: makeBot("bot-alice", "Alice"),
		bob:   makeBot("bot-bob", "Bob"),
		carol: makeBot("bot-carol", "Carol"),
	}
}

func replyTask(t *testing.T, st *store.FileStore, task protocol.DispatchTask, text string) protocol.DispatchTask {
	t.Helper()
	now := protocol.NowTimestamp()
	task.Reply = &protocol.TaskReply{Text: text, CreatedAt: now}
	task.Status = protocol.TaskStatusCompleted
	task.CompletedAt = &now
	if err := st.UpsertTask(task); err != nil {
		t.Fatalf("写入回复任务失败: %v", err)
	}
	return task
}

func TestCreateGroupValidatesMembers(t *testing.T) {
	f := newGroupFixture(t)

	if _, err := f.svc.CreateGroup("单人", []string{f.alice.ID}); !errors.Is(err, ErrInvalidMembers) {
		t.Fatalf("单人建群应返回 ErrInvalidMembers，实际: %v", err)
	}
	if _, err := f.svc.CreateGroup("幽灵", []string{f.alice.ID, "missing"}); !errors.Is(err, ErrInvalidMembers) {
		t.Fatalf("包含不存在成员应返回 ErrInvalidMembers，实际: %v", err)
	}

	grp, err := f.svc.CreateGroup(" 产品组 ", []string{f.alice.ID, f.bob.ID, f.alice.ID})
	if err != nil {
		t.Fatalf("建群失败: %v", err)
	}
	if grp.Name != "产品组" {
		t.Fatalf("群名应去除首尾空白，实际: %q", grp.Name)
	}
	if !slices.Equal(grp.MemberIDs, []string{f.alice.ID, f.bob.ID}) {
		t.Fatalf("成员应去重保序，实际: %v", grp.MemberIDs)
	}
	loaded := f.store.LoadGroups()
	if len(loaded) != 1 || loaded[0].ID != grp.ID {
		t.Fatalf("持久化群列表异常: %+v", loaded)
	}

	unnamed, err := f.svc.CreateGroup("   ", []string{f.alice.ID, f.bob.ID})
	if err != nil {
		t.Fatalf("空名建群失败: %v", err)
	}
	if unnamed.Name != "Alice、Bob" {
		t.Fatalf("未命名群应拼接成员名，实际: %q", unnamed.Name)
	}
}

func TestUserMessageFansOutWithAttachments(t *testing.T) {
	f := newGroupFixture(t)
	grp, err := f.svc.CreateGroup("产品组", []string{f.alice.ID, f.bob.ID})
	if err != nil {
		t.Fatalf("建群失败: %v", err)
	}
	briefPath := filepath.Join(f.root, "brief.txt")
	if err := os.WriteFile(briefPath, []byte("需求"), 0o644); err != nil {
		t.Fatalf("写入临时附件失败: %v", err)
	}
	att := &protocol.MessageAttachments{
		Items: []protocol.AttachmentItem{{
			ID:          "att-1",
			Kind:        "file",
			DisplayName: "brief.txt",
			PathOrURL:   briefPath,
			IsTemporary: true,
		}},
	}

	post, invited, err := f.svc.PostUserMessage(grp.ID, "周会议题有哪些？", nil, att)
	if err != nil {
		t.Fatalf("发送群消息失败: %v", err)
	}
	if len(invited) != 0 {
		t.Fatalf("未 @ 群外 Bot 不应拉群，实际: %v", invited)
	}
	if !isGroupPost(post) || post.Status != protocol.TaskStatusCompleted {
		t.Fatalf("用户发言应落盘为已完成群主贴: %+v", post)
	}
	if post.Attachments == nil || len(post.Attachments.Items) != 1 || !strings.HasPrefix(post.Attachments.Items[0].PathOrURL, dataDir(f.root, grp.ID)) {
		t.Fatalf("群主贴附件应归档到群目录: %+v", post.Attachments)
	}

	deliveries, err := f.svc.PrepareDeliveries(grp.ID)
	if err != nil {
		t.Fatalf("PrepareDeliveries 失败: %v", err)
	}
	if len(deliveries) != 2 {
		t.Fatalf("无 @ 时应投递给全体 2 名成员，实际: %d", len(deliveries))
	}
	gotIDs := []string{deliveries[0].Bot.ID, deliveries[1].Bot.ID}
	slices.Sort(gotIDs)
	if !slices.Equal(gotIDs, []string{f.alice.ID, f.bob.ID}) {
		t.Fatalf("投递成员不符: %v", gotIDs)
	}
	for _, d := range deliveries {
		if d.Kind != DeliveryKindTask || !IsGroupMemberTask(d.Task) {
			t.Fatalf("应生成群成员新任务: %+v", d)
		}
		if !strings.Contains(d.Task.Prompt, "<members>") || !strings.Contains(d.Task.Prompt, "周会议题有哪些？") {
			t.Fatalf("投递正文缺少成员列表或发言内容: %s", d.Task.Prompt)
		}
		if d.Task.Attachments == nil || len(d.Task.Attachments.Items) != 1 || d.Task.Attachments.Items[0].DisplayName != "brief.txt" {
			t.Fatalf("成员任务应转发用户发言附件: %+v", d.Task.Attachments)
		}
	}

	// 已投递过的消息不会重复投递
	again, err := f.svc.PrepareDeliveries(grp.ID)
	if err != nil || len(again) != 0 {
		t.Fatalf("已投递消息不应重复投递: len=%d err=%v", len(again), err)
	}
}

func TestBusyMemberGetsMentionAsFollowUp(t *testing.T) {
	f := newGroupFixture(t)
	grp, err := f.svc.CreateGroup("产品组", []string{f.alice.ID, f.bob.ID})
	if err != nil {
		t.Fatalf("建群失败: %v", err)
	}

	if _, _, err := f.svc.PostUserMessage(grp.ID, "第一条", nil, nil); err != nil {
		t.Fatalf("发言失败: %v", err)
	}
	first, err := f.svc.PrepareDeliveries(grp.ID)
	if err != nil || len(first) != 2 {
		t.Fatalf("首轮投递异常: len=%d err=%v", len(first), err)
	}
	var aliceTask, bobTask protocol.DispatchTask
	for _, d := range first {
		if d.Bot.ID == f.alice.ID {
			aliceTask = d.Task
		} else {
			bobTask = d.Task
		}
	}
	bobTask.Status = protocol.TaskStatusRunning
	if err := f.store.UpsertTask(bobTask); err != nil {
		t.Fatalf("更新 Bob 任务状态失败: %v", err)
	}

	// Alice @Bob；Bob 还没回复，作为补充插进 Bob 的当前任务（不含已看过的「第一条」与 <members>）
	completedAlice := replyTask(t, f.store, aliceTask, "@Bob 你来补充细节")
	if _, err := f.svc.RecordCompletion(completedAlice); err != nil {
		t.Fatalf("RecordCompletion 失败: %v", err)
	}
	inserted, err := f.svc.PrepareDeliveries(grp.ID)
	if err != nil || len(inserted) != 1 || inserted[0].Kind != DeliveryKindFollowUp {
		t.Fatalf("应为插给 Bob 的补充投递，实际: %+v err=%v", inserted, err)
	}
	if inserted[0].Bot.ID != f.bob.ID || inserted[0].Task.ID != bobTask.ID || inserted[0].FollowUp == nil {
		t.Fatalf("补充投递归属异常: %+v", inserted[0])
	}
	fuPrompt := inserted[0].FollowUp.Prompt
	if !strings.Contains(fuPrompt, "你来补充细节") || strings.Contains(fuPrompt, "第一条") || strings.Contains(fuPrompt, "<members>") {
		t.Fatalf("补充投递正文异常: %s", fuPrompt)
	}

	// Bob 已回复但本轮仍为 running：用户再发言先不投，等 Bob 结束后开新任务补投
	bobTask = inserted[0].Task
	bobTask.Reply = &protocol.TaskReply{Text: "收到", CreatedAt: protocol.NowTimestamp()}
	if err := f.store.UpsertTask(bobTask); err != nil {
		t.Fatalf("写入 Bob 回复失败: %v", err)
	}
	if _, _, err := f.svc.PostUserMessage(grp.ID, "第二条", nil, nil); err != nil {
		t.Fatalf("第二条发言失败: %v", err)
	}
	mid, err := f.svc.PrepareDeliveries(grp.ID)
	if err != nil || len(mid) != 1 || mid[0].Bot.ID != f.alice.ID {
		t.Fatalf("Bob 已回复未结束时只应投递 Alice，实际: %+v err=%v", mid, err)
	}

	bobTask.Status = protocol.TaskStatusCompleted
	if err := f.store.UpsertTask(bobTask); err != nil {
		t.Fatalf("完成 Bob 任务失败: %v", err)
	}
	next, err := f.svc.PrepareDeliveries(grp.ID)
	if err != nil || len(next) != 1 || next[0].Kind != DeliveryKindTask || next[0].Bot.ID != f.bob.ID {
		t.Fatalf("Bob 结束后应开新任务补投，实际: %+v err=%v", next, err)
	}
	if !strings.Contains(next[0].Task.Prompt, "第二条") || strings.Contains(next[0].Task.Prompt, "你来补充细节") {
		t.Fatalf("补投正文应仅含未看过消息: %s", next[0].Task.Prompt)
	}
}

func TestSameSecondMessageIsNotSkipped(t *testing.T) {
	f := newGroupFixture(t)
	grp, err := f.svc.CreateGroup("产品组", []string{f.alice.ID, f.bob.ID})
	if err != nil {
		t.Fatalf("建群失败: %v", err)
	}
	post, _, err := f.svc.PostUserMessage(grp.ID, "第一条", nil, nil)
	if err != nil {
		t.Fatalf("发言失败: %v", err)
	}
	first, err := f.svc.PrepareDeliveries(grp.ID)
	if err != nil {
		t.Fatalf("投递失败: %v", err)
	}
	for _, d := range first {
		replyTask(t, f.store, d.Task, "好")
	}
	// 同一秒落盘且 ID 字典序更小，按 (createdAt, id) 排在前面也不应漏投
	gid := grp.ID
	sameSecond := protocol.DispatchTask{
		ID:        "0",
		BotID:     grp.ID,
		BotName:   grp.Name,
		Prompt:    "同一秒的插话",
		GroupID:   &gid,
		CreatedAt: post.CreatedAt,
		Status:    protocol.TaskStatusCompleted,
	}
	if err := f.store.UpsertTask(sameSecond); err != nil {
		t.Fatalf("写入同秒消息失败: %v", err)
	}
	next, err := f.svc.PrepareDeliveries(grp.ID)
	if err != nil || len(next) != 2 {
		t.Fatalf("同秒更小 ID 的新消息不应被跳过，实际: len=%d err=%v", len(next), err)
	}
}

func TestBotMessagesOnlyReachMentionedMembersAndCarryUnseenContext(t *testing.T) {
	f := newGroupFixture(t)
	grp, err := f.svc.CreateGroup("产品组", []string{f.alice.ID, f.bob.ID, f.carol.ID})
	if err != nil {
		t.Fatalf("建群失败: %v", err)
	}
	if _, _, err := f.svc.PostUserMessage(grp.ID, "大家好", nil, nil); err != nil {
		t.Fatalf("发言失败: %v", err)
	}
	deliveries, err := f.svc.PrepareDeliveries(grp.ID)
	if err != nil || len(deliveries) != 3 {
		t.Fatalf("首轮应投递 3 人: len=%d err=%v", len(deliveries), err)
	}
	taskByBot := make(map[string]protocol.DispatchTask, 3)
	for _, d := range deliveries {
		taskByBot[d.Bot.ID] = d.Task
	}

	if _, err := f.svc.RecordCompletion(replyTask(t, f.store, taskByBot[f.alice.ID], "我是 Alice")); err != nil {
		t.Fatalf("RecordCompletion 失败: %v", err)
	}
	if _, err := f.svc.RecordCompletion(replyTask(t, f.store, taskByBot[f.bob.ID], "我是 Bob")); err != nil {
		t.Fatalf("RecordCompletion 失败: %v", err)
	}
	none, err := f.svc.PrepareDeliveries(grp.ID)
	if err != nil || len(none) != 0 {
		t.Fatalf("Bot 未 @ 任何人时不应触发投递: %+v err=%v", none, err)
	}

	if _, err := f.svc.RecordCompletion(replyTask(t, f.store, taskByBot[f.carol.ID], "@Alice 你负责哪块？")); err != nil {
		t.Fatalf("RecordCompletion 失败: %v", err)
	}
	next, err := f.svc.PrepareDeliveries(grp.ID)
	if err != nil || len(next) != 1 || next[0].Bot.ID != f.alice.ID {
		t.Fatalf("应仅投递给被 @ 的 Alice: %+v err=%v", next, err)
	}
	// Bob 的发言虽未触发 Alice，也应作为未读上下文带上，且不含 Alice 自己的发言
	if !strings.Contains(next[0].Task.Prompt, "我是 Bob") || strings.Contains(next[0].Task.Prompt, "我是 Alice") {
		t.Fatalf("未读上下文拼装异常: %s", next[0].Task.Prompt)
	}
	if !strings.Contains(next[0].Task.Prompt, `<message from="Carol" mentions_you="true">`) {
		t.Fatalf("应标注 mentions_you=\"true\": %s", next[0].Task.Prompt)
	}
	if got := len(messagesFromTasks(f.store.LoadTasks(), grp.ID)); got != 4 {
		t.Fatalf("群消息总数应为 4，实际: %d", got)
	}
}

func TestUserMentionOnlyReachesMentionedAndInvitesOutsideBot(t *testing.T) {
	f := newGroupFixture(t)
	grp, err := f.svc.CreateGroup("产品组", []string{f.alice.ID, f.bob.ID})
	if err != nil {
		t.Fatalf("建群失败: %v", err)
	}

	// @ 群外 Carol 自动拉群并只投递 Carol
	_, invited, err := f.svc.PostUserMessage(grp.ID, "@Carol 你也来看看", nil, nil)
	if err != nil {
		t.Fatalf("发言失败: %v", err)
	}
	if !slices.Equal(invited, []string{f.carol.ID}) {
		t.Fatalf("应返回被拉入群的 Carol，实际: %v", invited)
	}
	groups := f.store.LoadGroups()
	if !slices.Equal(groups[0].MemberIDs, []string{f.alice.ID, f.bob.ID, f.carol.ID}) {
		t.Fatalf("群成员应追加 Carol: %v", groups[0].MemberIDs)
	}

	first, err := f.svc.PrepareDeliveries(grp.ID)
	if err != nil || len(first) != 1 || first[0].Bot.ID != f.carol.ID {
		t.Fatalf("应仅投递给 Carol: %+v err=%v", first, err)
	}
	if !strings.Contains(first[0].Task.Prompt, `<message from="用户" mentions_you="true">`) {
		t.Fatalf("用户 @ 应带 mentions_you=\"true\": %s", first[0].Task.Prompt)
	}
	replyTask(t, f.store, first[0].Task, "看完了")

	// 用户无 @ 发言时全员投递，Alice/Bob 补看到之前错过的上下文
	if _, _, err := f.svc.PostUserMessage(grp.ID, "大家怎么看", nil, nil); err != nil {
		t.Fatalf("发言失败: %v", err)
	}
	second, err := f.svc.PrepareDeliveries(grp.ID)
	if err != nil || len(second) != 3 {
		t.Fatalf("无 @ 发言应投递给全员 3 人，实际: %d err=%v", len(second), err)
	}
	for _, d := range second {
		if d.Bot.ID == f.bob.ID {
			if !strings.Contains(d.Task.Prompt, "你也来看看") || !strings.Contains(d.Task.Prompt, "看完了") {
				t.Fatalf("Bob 应看到此前未触发它的完整增量上下文: %s", d.Task.Prompt)
			}
		}
	}
}

func TestBotOnlyRoundsAreCapped(t *testing.T) {
	f := newGroupFixture(t)
	grp, err := f.svc.CreateGroup("产品组", []string{f.alice.ID, f.bob.ID})
	if err != nil {
		t.Fatalf("建群失败: %v", err)
	}
	start := time.Now().Add(-100 * time.Second).UTC()
	gid := grp.ID
	if err := f.store.UpsertTask(protocol.DispatchTask{
		ID:        "post-0",
		BotID:     grp.ID,
		BotName:   grp.Name,
		Prompt:    "开始讨论",
		GroupID:   &gid,
		CreatedAt: protocol.NewTimestamp(start),
		Status:    protocol.TaskStatusCompleted,
	}); err != nil {
		t.Fatalf("写入初始发言失败: %v", err)
	}
	for i := 0; i < maxBotMessagesPerUserMessage; i++ {
		speaker, other := f.alice, f.bob
		if i%2 == 1 {
			speaker, other = f.bob, f.alice
		}
		ts := protocol.NewTimestamp(start.Add(time.Duration(i+1) * time.Second))
		if err := f.store.UpsertTask(protocol.DispatchTask{
			ID:        fmt.Sprintf("bot-msg-%02d", i),
			BotID:     speaker.ID,
			BotName:   speaker.Name,
			Prompt:    "",
			GroupID:   &gid,
			CreatedAt: ts,
			Status:    protocol.TaskStatusCompleted,
			Reply:     &protocol.TaskReply{Text: fmt.Sprintf("@%s 观点 %d", other.Name, i), CreatedAt: ts},
		}); err != nil {
			t.Fatalf("写入 Bot 发言失败: %v", err)
		}
	}
	capped, err := f.svc.PrepareDeliveries(grp.ID)
	if err != nil || len(capped) != 0 {
		t.Fatalf("达到连续发言上限后应停止投递，实际: len=%d err=%v", len(capped), err)
	}

	// 用户再次发言后恢复自动投递
	if _, _, err := f.svc.PostUserMessage(grp.ID, "继续", nil, nil); err != nil {
		t.Fatalf("用户恢复发言失败: %v", err)
	}
	resumed, err := f.svc.PrepareDeliveries(grp.ID)
	if err != nil || len(resumed) != 2 {
		t.Fatalf("用户发言后应恢复投递，实际: len=%d err=%v", len(resumed), err)
	}
}

func TestCollaborationDisabledBotIsIsolated(t *testing.T) {
	f := newGroupFixture(t)
	solo := f.carol
	solo.DisabledToolGroups = []string{protocol.ToolGroupCollaboration}
	if err := f.store.UpsertBot(solo); err != nil {
		t.Fatalf("更新 Carol 失败: %v", err)
	}

	// 1. 建群包含关闭协作的 Bot 报错
	if _, err := f.svc.CreateGroup("非法群", []string{f.alice.ID, solo.ID}); !errors.Is(err, ErrCollaborationDisabled) {
		t.Fatalf("应拒绝未开启协作的 Bot 建群，实际: %v", err)
	}

	// 2. @ 未开启协作的群外 Bot 既不拉群也不触发其他成员抢答
	grp, err := f.svc.CreateGroup("产品组", []string{f.alice.ID, f.bob.ID})
	if err != nil {
		t.Fatalf("建群失败: %v", err)
	}
	_, invited, err := f.svc.PostUserMessage(grp.ID, "@Carol 你来看看", nil, nil)
	if err != nil {
		t.Fatalf("发言失败: %v", err)
	}
	if len(invited) != 0 {
		t.Fatalf("不应拉入未开启协作的 Carol: %v", invited)
	}
	if ds, err := f.svc.PrepareDeliveries(grp.ID); err != nil || len(ds) != 0 {
		t.Fatalf("@ 群外未开启协作 Bot 不应误触发群内其他成员: %+v err=%v", ds, err)
	}

	// 3. 已有成员关闭协作后不投递且不出现在 <members>
	bobDisabled := f.bob
	bobDisabled.DisabledToolGroups = []string{protocol.ToolGroupCollaboration}
	if err := f.store.UpsertBot(bobDisabled); err != nil {
		t.Fatalf("更新 Bob 失败: %v", err)
	}
	if _, _, err := f.svc.PostUserMessage(grp.ID, "大家好", nil, nil); err != nil {
		t.Fatalf("发言失败: %v", err)
	}
	ds, err := f.svc.PrepareDeliveries(grp.ID)
	if err != nil || len(ds) != 1 || ds[0].Bot.ID != f.alice.ID {
		t.Fatalf("只应投递给开启协作的 Alice: %+v err=%v", ds, err)
	}
	if strings.Contains(ds[0].Task.Prompt, "Bob") {
		t.Fatalf("成员列表不应包含已关闭协作的 Bob: %s", ds[0].Task.Prompt)
	}
	replyTask(t, f.store, ds[0].Task, "收到")

	// 显式 @ 已关闭协作的成员也不投递
	if _, _, err := f.svc.PostUserMessage(grp.ID, "@Bob 回答一下", nil, nil); err != nil {
		t.Fatalf("发言失败: %v", err)
	}
	if ds2, err := f.svc.PrepareDeliveries(grp.ID); err != nil || len(ds2) != 0 {
		t.Fatalf("不应投递给已关闭协作的 Bob: %+v err=%v", ds2, err)
	}

	// 4. 已关闭协作的成员发出的回复忽略其 @ 拉群与群内触发
	dave := protocol.Bot{
		ID:               "bot-dave",
		Name:             "Dave",
		AgentID:          "agy",
		WorkspacePath:    filepath.Join(f.root, "bots", "Dave"),
		HerdrSessionName: "bot-dave",
		MemoryNamespace:  "bot-dave",
		CreatedAt:        protocol.NowTimestamp(),
	}
	if err := f.store.UpsertBot(dave); err != nil {
		t.Fatalf("写入 Dave 失败: %v", err)
	}
	gid := grp.ID
	now := protocol.NowTimestamp()
	bobLate := protocol.DispatchTask{
		ID:        "bob-late",
		BotID:     bobDisabled.ID,
		BotName:   bobDisabled.Name,
		Prompt:    "旧任务",
		GroupID:   &gid,
		CreatedAt: now,
		Status:    protocol.TaskStatusCompleted,
		Reply:     &protocol.TaskReply{Text: "@Alice @Dave 帮我看一下", CreatedAt: now},
	}
	if err := f.store.UpsertTask(bobLate); err != nil {
		t.Fatalf("写入任务失败: %v", err)
	}
	lateInvited, err := f.svc.RecordCompletion(bobLate)
	if err != nil || len(lateInvited) != 0 {
		t.Fatalf("关闭协作的成员不应拉人: %v err=%v", lateInvited, err)
	}
	if ds3, err := f.svc.PrepareDeliveries(grp.ID); err != nil || len(ds3) != 0 {
		t.Fatalf("关闭协作的成员发言不应触发其他成员: %+v err=%v", ds3, err)
	}

	// 5. 手打 @ 转胶囊时跳过未开启协作的 Bot
	txt := "@Alice 和 @Bob 看看"
	tokenized := tokenizeMentions([]protocol.MessageSegment{{Type: protocol.SegmentTypeText, Text: &txt}}, []protocol.Bot{f.alice, bobDisabled})
	var titles []string
	for _, seg := range tokenized {
		if seg.Type == protocol.SegmentTypeToken && seg.Token != nil {
			titles = append(titles, seg.Token.Title)
		}
	}
	if !slices.Equal(titles, []string{"Alice"}) {
		t.Fatalf("手打 @ 转胶囊应跳过未开启协作的 Bob，实际: %v", titles)
	}
}

func TestRouteMessageSelfFilterAndMemberCap(t *testing.T) {
	bots := make([]protocol.Bot, 0, 8)
	for i := 0; i < 8; i++ {
		bots = append(bots, protocol.Bot{
			ID:               fmt.Sprintf("b%d", i),
			Name:             fmt.Sprintf("Bot%d", i),
			HerdrSessionName: fmt.Sprintf("bot-%d", i),
		})
	}
	grp := protocol.BotGroup{
		ID:        "g1",
		Name:      "大群",
		MemberIDs: []string{"b0", "b1", "b2", "b3", "b4"},
	}

	// 自发消息 @ 自己不回环；同时 @ 两个群外 Bot 但群上限为 6，只拉入 1 个
	senderID := "b0"
	res := routeMessage(groupMessage{
		ID:          "m1",
		SenderBotID: &senderID,
		Text:        "@Bot0 @Bot1 @Bot5 @Bot6 一起看",
	}, grp, bots)

	if !slices.Equal(res.InvitedBotIDs, []string{"b5"}) {
		t.Fatalf("达到上限 6 时只应拉入 Bot5，实际: %v", res.InvitedBotIDs)
	}
	gotRecipientIDs := make([]string, 0, len(res.Recipients))
	for _, r := range res.Recipients {
		gotRecipientIDs = append(gotRecipientIDs, r.ID)
	}
	if !slices.Equal(gotRecipientIDs, []string{"b1", "b5"}) {
		t.Fatalf("应过滤自发消息 Bot0 并投递 Bot1 与新拉入的 Bot5，实际: %v", gotRecipientIDs)
	}
}

func TestTokenizeMentionsLongestFirstAndEmailBoundary(t *testing.T) {
	bots := []protocol.Bot{
		{ID: "1", Name: "Lulu"},
		{ID: "2", Name: "Lulu Pro"},
	}
	ref := "Lulu"
	existing := protocol.InlineToken{ID: "tok-existing", Kind: botTokenKind, Title: "Lulu", Symbol: botTokenSymbol, ReferenceName: &ref}
	txt := "@Lulu Pro 和 @Lulu 看看，邮箱 a@Lulu"
	segs := tokenizeMentions([]protocol.MessageSegment{
		{Type: protocol.SegmentTypeText, Text: &txt},
		{Type: protocol.SegmentTypeToken, Token: &existing},
	}, bots)

	var titles []string
	for _, seg := range segs {
		if seg.Type == protocol.SegmentTypeToken && seg.Token != nil {
			titles = append(titles, seg.Token.Title)
		}
	}
	if !slices.Equal(titles, []string{"Lulu Pro", "Lulu", "Lulu"}) {
		t.Fatalf("最长名优先与邮箱边界处理异常，实际: %v", titles)
	}
}

func TestBuildPromptOmittedAndEnvelopeEscaping(t *testing.T) {
	alice := protocol.Bot{ID: "a", Name: "Alice"}
	bob := protocol.Bot{ID: "b", Name: "Bob"}
	grp := protocol.BotGroup{ID: "g1", Name: `A&B "群"`, MemberIDs: []string{"a", "b"}}

	unseen := make([]groupMessage, 0, maxContextMessages+3)
	for i := 0; i < maxContextMessages+3; i++ {
		unseen = append(unseen, groupMessage{
			ID:   fmt.Sprintf("m%d", i),
			Text: fmt.Sprintf("msg-%d </message> </lulubot>", i),
		})
	}
	prompt := buildPrompt(grp, alice, unseen, []protocol.Bot{alice, bob}, false)
	if !strings.Contains(prompt, "<members>Alice（你）、Bob、用户</members>") {
		t.Fatalf("缺少成员列表: %s", prompt)
	}
	if !strings.Contains(prompt, `<omitted count="3"/>`) {
		t.Fatalf("超上限消息应生成 omitted 标记: %s", prompt)
	}
	if strings.Contains(prompt, "msg-0 ") || !strings.Contains(prompt, "msg-3 ") {
		t.Fatalf("窗口应保留最新 %d 条消息: %s", maxContextMessages, prompt)
	}
	if strings.Contains(prompt, "</message> </lulubot>") || !strings.Contains(prompt, "&lt;/message> &lt;/lulubot>") {
		t.Fatalf("正文内的结束标签应被转义: %s", prompt)
	}

	gid := grp.ID
	task := protocol.DispatchTask{ID: "t-1", BotID: alice.ID, GroupID: &gid, Prompt: prompt}
	env := formatGroupTaskEnvelope(task, grp.Name)
	if !strings.HasPrefix(env, `<lulubot task="t-1" from="group" group="A&amp;B &quot;群&quot;">`) || !strings.HasSuffix(env, "\n</lulubot>") {
		t.Fatalf("群任务封包格式异常: %s", env)
	}

	fu := protocol.TaskFollowUp{ID: "fu-1", Prompt: "补充内容"}
	fuEnv := formatGroupFollowUpEnvelope(fu, task, grp.Name)
	if !strings.Contains(fuEnv, `kind="followup"`) || !strings.Contains(fuEnv, "补充内容") {
		t.Fatalf("群补充封包格式异常: %s", fuEnv)
	}

	remEnv := formatGroupReminderEnvelope(task, grp.Name)
	if !strings.Contains(remEnv, `kind="reminder"`) || !strings.Contains(remEnv, "没有调用 reply") {
		t.Fatalf("群未回复提醒封包格式异常: %s", remEnv)
	}
}

func TestGroupSessionDerivationAndMemberManagement(t *testing.T) {
	f := newGroupFixture(t)

	session := GroupSession(f.alice, "abcdef123456", true)
	if session.ID != f.alice.ID || session.WorkspacePath != f.alice.WorkspacePath {
		t.Fatalf("群会话不应改变 Bot ID 或工作目录: %+v", session)
	}
	if session.HerdrSessionName != f.alice.HerdrSessionName+"-gabcdef" {
		t.Fatalf("群会话终端名不符: %s", session.HerdrSessionName)
	}
	if !isGroupSessionName(session.HerdrSessionName, f.alice.HerdrSessionName) {
		t.Fatalf("IsGroupSessionName 应返回 true")
	}
	if !session.HasConversation || session.SessionID == nil {
		t.Fatalf("群会话状态不符: %+v", session)
	}
	uuidRe := regexp.MustCompile(`^[0-9a-f]{8}-[0-9a-f]{4}-3[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$`)
	if !uuidRe.MatchString(*session.SessionID) {
		t.Fatalf("派生会话 ID 应为合法 UUID v3: %s", *session.SessionID)
	}
	if *session.SessionID != *GroupSession(f.alice, "abcdef123456", false).SessionID {
		t.Fatalf("同一群派生会话 ID 应确定性一致")
	}
	if *session.SessionID == *GroupSession(f.alice, "zzzzzz", false).SessionID {
		t.Fatalf("不同群派生会话 ID 应不同")
	}

	// 重命名与移出成员（不低于 MinMembers）
	grp, err := f.svc.CreateGroup("旧名", []string{f.alice.ID, f.bob.ID, f.carol.ID})
	if err != nil {
		t.Fatalf("建群失败: %v", err)
	}
	renamed, err := f.svc.RenameGroup(grp.ID, " 新名 ")
	if err != nil || renamed.Name != "新名" {
		t.Fatalf("重命名失败: %+v err=%v", renamed, err)
	}
	afterRemove, removed, err := f.svc.RemoveMember(grp.ID, f.carol.ID)
	if err != nil || !removed || len(afterRemove.MemberIDs) != 2 {
		t.Fatalf("移出第 3 名成员失败: %+v removed=%v err=%v", afterRemove, removed, err)
	}
	// 只剩 2 人时不能继续移出
	_, removedAgain, err := f.svc.RemoveMember(grp.ID, f.bob.ID)
	if err != nil || removedAgain {
		t.Fatalf("达到成员下限时不应允许继续移出: removed=%v err=%v", removedAgain, err)
	}
}

func TestRemoveBotFromAllGroupsClonesSeenIDsAndAtomicUpdateTask(t *testing.T) {
	f := newGroupFixture(t)
	grp, err := f.svc.CreateGroup("开发群", []string{f.alice.ID, f.bob.ID, f.carol.ID})
	if err != nil {
		t.Fatalf("建群失败: %v", err)
	}
	grp.SeenIDs = map[string][]string{
		f.alice.ID: {"m1"},
		f.carol.ID: {"m1"},
	}
	if err := f.store.UpsertGroup(grp); err != nil {
		t.Fatalf("写入 SeenIDs 失败: %v", err)
	}
	if err := f.svc.RemoveBotFromAllGroups(f.carol.ID); err != nil {
		t.Fatalf("RemoveBotFromAllGroups 失败: %v", err)
	}
	loaded := f.store.LoadGroups()
	if len(loaded) != 1 || len(loaded[0].MemberIDs) != 2 {
		t.Fatalf("Carol 应被移出群聊: %+v", loaded)
	}
	if _, exists := loaded[0].SeenIDs[f.carol.ID]; exists {
		t.Fatalf("Carol 的 SeenIDs 应已清除: %+v", loaded[0].SeenIDs)
	}

	// 验证 UpdateTask 原子条件校验：当任务已有 Reply 时拒绝追加 followUp
	now := protocol.NowTimestamp()
	gid := grp.ID
	tk := protocol.DispatchTask{
		ID:        "tk-atomic-1",
		BotID:     f.alice.ID,
		BotName:   f.alice.Name,
		Prompt:    "p",
		GroupID:   &gid,
		CreatedAt: now,
		Status:    protocol.TaskStatusRunning,
		Reply:     &protocol.TaskReply{Text: "已回复", CreatedAt: now},
	}
	if err := f.store.UpsertTask(tk); err != nil {
		t.Fatalf("写入任务失败: %v", err)
	}
	_, updated, err := f.store.UpdateTask(tk.ID, func(cur *protocol.DispatchTask) bool {
		if cur.Status != protocol.TaskStatusRunning || cur.Reply != nil {
			return false
		}
		cur.FollowUps = append(cur.FollowUps, protocol.TaskFollowUp{ID: "fu-x", Prompt: "x", CreatedAt: now})
		return true
	})
	if err != nil || updated {
		t.Fatalf("已有 Reply 的任务不应允许原子追加 followUp: updated=%v err=%v", updated, err)
	}
}
