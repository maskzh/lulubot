package protocol

import (
	"encoding/json"
	"errors"
	"strings"
	"testing"
	"time"
)

func strPtr(s string) *string { return &s }
func intPtr(i int) *int       { return &i }

func TestTimestampWireAndDiskAndTimezone(t *testing.T) {
	base := time.Date(2026, 12, 15, 9, 40, 1, 123*1e6, time.UTC)
	ts := NewTimestamp(base)

	wireBytes, err := json.Marshal(ts)
	if err != nil {
		t.Fatalf("线协议编码时间戳失败: %v", err)
	}
	if string(wireBytes) != `"2026-12-15T09:40:01.123Z"` {
		t.Fatalf("线协议时间戳应带毫秒: got %s", wireBytes)
	}

	// 校验 0.001s 回退精度不丢失
	rollback := NewTimestamp(time.Date(2026, 12, 15, 9, 40, 1, 0, time.UTC).Add(-time.Millisecond))
	rbBytes, err := json.Marshal(rollback)
	if err != nil {
		t.Fatalf("编码回退时间戳失败: %v", err)
	}
	if string(rbBytes) != `"2026-12-15T09:40:00.999Z"` {
		t.Fatalf("回退 1ms 时间戳不正确: got %s", rbBytes)
	}

	// 校验磁盘序列化为整秒 UTC RFC3339
	type diskDoc struct {
		CreatedAt Timestamp `json:"createdAt"`
	}
	diskBytes, err := MarshalDisk(diskDoc{CreatedAt: ts}, false)
	if err != nil {
		t.Fatalf("磁盘编码失败: %v", err)
	}
	if string(diskBytes) != `{"createdAt":"2026-12-15T09:40:01Z"}` {
		t.Fatalf("磁盘时间戳应为整秒 UTC: got %s", diskBytes)
	}

	// 解码器需同时兼容无小数秒、带小数秒与时区偏移
	cases := []string{
		`"2026-12-15T09:40:01Z"`,
		`"2026-12-15T09:40:01.123Z"`,
		`"2026-12-15T17:40:01+08:00"`,
		`"2026-12-15T17:40:01.123456+08:00"`,
	}
	for _, raw := range cases {
		var parsed Timestamp
		if err := json.Unmarshal([]byte(raw), &parsed); err != nil {
			t.Fatalf("解码时间戳 %s 失败: %v", raw, err)
		}
		if parsed.UTC().Year() != 2026 || parsed.UTC().Hour() != 9 {
			t.Fatalf("解码时间 %s 结果异常: %v", raw, parsed.UTC())
		}
	}

	// Unix 秒浮点数（read-cursors.json）往返不丢 1ms 回退精度
	u := TimeToUnixSeconds(rollback.Time)
	back := UnixSecondsToTime(u)
	backJSON, _ := json.Marshal(NewTimestamp(back))
	if string(backJSON) != `"2026-12-15T09:40:00.999Z"` {
		t.Fatalf("Unix 浮点秒往返精度丢失: got %s", backJSON)
	}
}

func TestTaggedUnionsGoldenJSON(t *testing.T) {
	fixed := NewTimestamp(time.Date(2026, 12, 15, 9, 40, 1, 0, time.UTC))

	// 1. IMConnectionState
	imCases := []struct {
		name string
		val  IMConnectionState
		want string
	}{
		{"disconnected", IMConnectionState{State: IMStateDisconnected}, `{"state":"disconnected"}`},
		{"connecting", IMConnectionState{State: IMStateConnecting}, `{"state":"connecting"}`},
		{"connected", IMConnectionState{State: IMStateConnected, BotDisplayName: strPtr("Lulu")}, `{"state":"connected","botDisplayName":"Lulu"}`},
		{"failed", IMConnectionState{State: IMStateFailed, Message: strPtr("invalid app_secret")}, `{"state":"failed","message":"invalid app_secret"}`},
	}
	for _, tc := range imCases {
		got, err := json.Marshal(tc.val)
		if err != nil {
			t.Fatalf("IMConnectionState(%s) 编码失败: %v", tc.name, err)
		}
		if string(got) != tc.want {
			t.Fatalf("IMConnectionState(%s) 编码不符: got %s want %s", tc.name, got, tc.want)
		}
		var round IMConnectionState
		if err := json.Unmarshal(got, &round); err != nil || round.State != tc.val.State {
			t.Fatalf("IMConnectionState(%s) 解码失败: err=%v got=%+v", tc.name, err, round)
		}
	}

	// 2. TailnetStatus（含 state="error" 兼容解码）
	tnRunning := TailnetStatus{
		State:     TailnetStateRunning,
		DNSName:   strPtr("mac-lulubot.tail.ts.net"),
		Address:   strPtr("100.64.0.1"),
		KeyExpiry: &fixed,
		Relay:     strPtr("tok"),
		PeerCount: intPtr(3),
	}
	tnBytes, err := json.Marshal(tnRunning)
	if err != nil {
		t.Fatalf("TailnetStatus running 编码失败: %v", err)
	}
	wantTN := `{"state":"running","dnsName":"mac-lulubot.tail.ts.net","address":"100.64.0.1","keyExpiry":"2026-12-15T09:40:01.000Z","relay":"tok","peerCount":3}`
	if string(tnBytes) != wantTN {
		t.Fatalf("TailnetStatus running 编码不符: got %s want %s", tnBytes, wantTN)
	}
	var tnErr TailnetStatus
	if err := json.Unmarshal([]byte(`{"state":"error","message":"boom","extra":123}`), &tnErr); err != nil {
		t.Fatalf("TailnetStatus error 兼容解码失败: %v", err)
	}
	if tnErr.State != TailnetStateFailed || tnErr.Message == nil || *tnErr.Message != "boom" {
		t.Fatalf("TailnetStatus error 兼容结果异常: %+v", tnErr)
	}

	// 3. SubagentElapsed
	working := SubagentElapsed{Type: SubagentElapsedWorking, Since: &fixed}
	wb, err := json.Marshal(working)
	if err != nil || string(wb) != `{"type":"working","since":"2026-12-15T09:40:01.000Z"}` {
		t.Fatalf("SubagentElapsed working 编码失败: %s %v", wb, err)
	}
	stopped := SubagentElapsed{Type: SubagentElapsedStopped, Seconds: intPtr(42)}
	sb, err := json.Marshal(stopped)
	if err != nil || string(sb) != `{"type":"stopped","seconds":42}` {
		t.Fatalf("SubagentElapsed stopped 编码失败: %s %v", sb, err)
	}

	// 4. BotNotificationKind
	notif := BotNotificationKind{
		Kind:         NotifyKindScheduleFailed,
		ScheduleID:   strPtr("sched-1"),
		ScheduleName: strPtr("日报"),
		Reason:       strPtr("timeout"),
	}
	nb, err := json.Marshal(notif)
	if err != nil {
		t.Fatalf("BotNotificationKind 编码失败: %v", err)
	}
	if string(nb) != `{"kind":"scheduleFailed","reason":"timeout","scheduleId":"sched-1","scheduleName":"日报"}` {
		t.Fatalf("BotNotificationKind 编码不符: got %s", nb)
	}
	var notifBack BotNotificationKind
	if err := json.Unmarshal(nb, &notifBack); err != nil || notifBack.Kind != NotifyKindScheduleFailed {
		t.Fatalf("BotNotificationKind 解码失败: %v %+v", err, notifBack)
	}

	// 5. MessageSegment
	segText := MessageSegment{Type: SegmentTypeText, Text: strPtr("hello")}
	tb, err := json.Marshal(segText)
	if err != nil || string(tb) != `{"type":"text","text":"hello"}` {
		t.Fatalf("MessageSegment text 编码失败: %s %v", tb, err)
	}
	segTok := MessageSegment{Type: SegmentTypeToken, Token: &InlineToken{ID: "t1", Kind: "bot", Title: "Lulu", Symbol: "sparkles"}}
	tokB, err := json.Marshal(segTok)
	if err != nil || !strings.Contains(string(tokB), `"type":"token"`) {
		t.Fatalf("MessageSegment token 编码失败: %s %v", tokB, err)
	}

	// 6. ScheduleKind & ScheduleRunStatus
	cronKind := ScheduleKind{Type: ScheduleKindCron, Expression: strPtr("0 9 * * *")}
	cb, err := json.Marshal(cronKind)
	if err != nil || string(cb) != `{"type":"cron","expression":"0 9 * * *"}` {
		t.Fatalf("ScheduleKind cron 编码失败: %s %v", cb, err)
	}
	onceKind := ScheduleKind{Type: ScheduleKindOnce, FireAt: &fixed}
	ob, err := json.Marshal(onceKind)
	if err != nil || string(ob) != `{"type":"once","fireAt":"2026-12-15T09:40:01.000Z"}` {
		t.Fatalf("ScheduleKind once 编码失败: %s %v", ob, err)
	}
	runFailed := ScheduleRunStatus{Type: ScheduleRunFailed, Message: strPtr("err")}
	rfb, err := json.Marshal(runFailed)
	if err != nil || string(rfb) != `{"type":"failed","message":"err"}` {
		t.Fatalf("ScheduleRunStatus failed 编码失败: %s %v", rfb, err)
	}
}

func TestNonNilCollectionsAndMCPSessionNull(t *testing.T) {
	// 零值 EngineSnapshot 编码不得包含任何 null 集合
	snap := EngineSnapshot{ServerSettings: DefaultServerSettings()}
	raw, err := json.Marshal(snap)
	if err != nil {
		t.Fatalf("EngineSnapshot 编码失败: %v", err)
	}
	text := string(raw)
	for _, field := range []string{
		`"bots":[]`, `"agents":[]`, `"threads":[]`,
		`"tasks":[]`, `"surfaces":[]`, `"schedules":[]`, `"imStatuses":[]`,
		`"sharedSkills":[]`, `"installedAgentIds":[]`,
		`"threadStatuses":{}`, `"sessionTitles":{}`, `"threadActivities":{}`,
		`"subagentsByThread":{}`,
		`"readCursors":{}`, `"botModels":{}`, `"botUsages":{}`,
	} {
		if !strings.Contains(text, field) {
			t.Fatalf("EngineSnapshot 缺少非空集合字段 %s: %s", field, text)
		}
	}

	// mcpSession(nil) 必须显式输出 {"mcpSession":null}
	frame := NewReplyFrame(7, MCPSessionReply(nil))
	fb, err := json.Marshal(frame)
	if err != nil {
		t.Fatalf("mcpSession(nil) 编码失败: %v", err)
	}
	if string(fb) != `{"id":7,"result":{"mcpSession":null}}` {
		t.Fatalf("mcpSession(nil) 编码不符: got %s", fb)
	}
	decoded, err := DecodeServerFrame(fb)
	if err != nil || decoded.Frame == nil || decoded.Frame.Reply == nil {
		t.Fatalf("mcpSession(nil) 解码失败: %v", err)
	}
	if decoded.Frame.Reply.Kind != ReplyKindMCPSession || decoded.Frame.Reply.MCPSession != nil {
		t.Fatalf("mcpSession(nil) 应无状态识别为 ReplyKindMCPSession(nil): %+v", decoded.Frame.Reply)
	}
}

func TestFramesAndForwardCompatibility(t *testing.T) {
	// 未知枚举回退与未知字段忽略
	var agent ExternalAgent
	if err := json.Unmarshal([]byte(`{"id":"x","name":"X","command":["x"],"integration":"future-ai","isBuiltin":false,"unknownField":42}`), &agent); err != nil {
		t.Fatalf("ExternalAgent 前向兼容解码失败: %v", err)
	}
	if agent.Integration != IntegrationCodex {
		t.Fatalf("未知 AgentIntegration 应回退为 codex: got %s", agent.Integration)
	}

	var bot Bot
	if err := json.Unmarshal([]byte(`{"id":"b1","name":"Lulu","agentId":"codex","workspacePath":"/tmp","herdrSessionName":"bot-lulu","memoryNamespace":"bot-lulu","enabledMCPs":[],"enabledSkills":[],"createdAt":"2026-12-15T09:40:01Z","isLead":true,"hasConversation":false,"disabledToolGroups":["core","memory"],"extra":true}`), &bot); err != nil {
		t.Fatalf("Bot 前向兼容解码失败: %v", err)
	}
	if len(bot.DisabledToolGroups) != 1 || bot.DisabledToolGroups[0] != ToolGroupMemory {
		t.Fatalf("disabledToolGroups 应过滤 core: got %v", bot.DisabledToolGroups)
	}
	for _, bad := range []string{"future_group", "magpieImage", "magpieVideo", "artifactImage", "artifactVideo"} {
		var invalid Bot
		err := json.Unmarshal([]byte(`{"id":"b1","name":"Lulu","disabledToolGroups":["`+bad+`"]}`), &invalid)
		if !errors.Is(err, ErrUnknownToolGroup) {
			t.Fatalf("未知或旧名工具组 %q 应 fail-closed 拒绝, got %v", bad, err)
		}
	}

	// 未知事件静默降级并保留 seq
	inbound, err := DecodeServerFrame([]byte(`{"event":"futureMetric","seq":99,"data":{"x":1}}`))
	if err != nil {
		t.Fatalf("未知事件解码不应报错: %v", err)
	}
	if inbound.Frame != nil || inbound.UnknownEventName != "futureMetric" || inbound.UnknownEventSeq == nil || *inbound.UnknownEventSeq != 99 {
		t.Fatalf("未知事件应保留名称与 seq: %+v", inbound)
	}

	// Invoke 反向调用帧往返
	fixed := NewTimestamp(time.Date(2026, 12, 15, 9, 40, 1, 0, time.UTC))
	inv := NewInvokeFrame(SystemActionRequest{
		ID:        "act-1",
		Action:    "open_in_rex",
		Arguments: map[string]string{"subagent": "sub-1"},
		BotID:     strPtr("bot-1"),
		BotName:   strPtr("Lulu"),
		CreatedAt: fixed,
	})
	invBytes, err := json.Marshal(inv)
	if err != nil {
		t.Fatalf("Invoke 帧编码失败: %v", err)
	}
	invDecoded, err := DecodeServerFrame(invBytes)
	if err != nil || invDecoded.Frame == nil || invDecoded.Frame.Kind != ServerFrameInvoke || invDecoded.Frame.Invoke.Action != "open_in_rex" {
		t.Fatalf("Invoke 帧解码失败: %v %+v", err, invDecoded)
	}

	// ClientFrame 无参方法编码为 {} 且缺省 params 解码不报错
	cf, err := NewClientFrame(0, MethodSnapshot, nil)
	if err != nil {
		t.Fatalf("构造 ClientFrame 失败: %v", err)
	}
	cfb, err := json.Marshal(cf)
	if err != nil || string(cfb) != `{"id":0,"method":"snapshot","params":{}}` {
		t.Fatalf("无参 ClientFrame 编码不符: %s %v", cfb, err)
	}
	var cf2 ClientFrame
	if err := json.Unmarshal([]byte(`{"id":1,"method":"reload"}`), &cf2); err != nil {
		t.Fatalf("缺省 params 解码失败: %v", err)
	}
	var empty struct{}
	if err := cf2.DecodeParams(&empty); err != nil {
		t.Fatalf("DecodeParams 空载荷失败: %v", err)
	}

	// A2UIValue 往返保留 int / float / bool / null / array / object
	surface := BotSurface{
		ID:     "s1",
		BotID:  "b1",
		Mode:   SurfaceModeBlocking,
		Status: SurfaceStatusActive,
		Components: []map[string]A2UIValue{
			{
				"id":     A2UIString("root"),
				"count":  A2UIInt(3),
				"ratio":  A2UIFloat(0.5),
				"active": A2UIBool(true),
				"empty":  A2UINull(),
				"list":   A2UIArray(A2UIString("a")),
				"nested": A2UIObject(map[string]A2UIValue{"k": A2UIInt(1)}),
			},
		},
		CreatedAt: fixed,
		UpdatedAt: fixed,
	}
	sb, err := json.Marshal(surface)
	if err != nil {
		t.Fatalf("BotSurface 编码失败: %v", err)
	}
	var surfaceBack BotSurface
	if err := json.Unmarshal(sb, &surfaceBack); err != nil {
		t.Fatalf("BotSurface 解码失败: %v", err)
	}
	if surfaceBack.Components[0]["count"].Kind != A2UIKindInt || surfaceBack.Components[0]["count"].Int != 3 {
		t.Fatalf("A2UIValue 整数类型未保留: %+v", surfaceBack.Components[0]["count"])
	}
	if surfaceBack.Components[0]["ratio"].Kind != A2UIKindFloat || surfaceBack.Components[0]["ratio"].Float != 0.5 {
		t.Fatalf("A2UIValue 浮点类型未保留: %+v", surfaceBack.Components[0]["ratio"])
	}
}

func TestTailnetPeersReplyJSONRoundTrip(t *testing.T) {
	addr := "100.88.1.3"
	osName := "macOS"
	direct := false
	relay := "hkg"
	peers := []TailnetPeer{{
		Name:    "mac-mini",
		DNSName: "mac-mini.tail1234.ts.net",
		Address: &addr,
		Online:  true,
		OS:      &osName,
		Direct:  &direct,
		Relay:   &relay,
	}}
	raw, err := json.Marshal(NewReplyFrame(7, TailnetPeersReply(peers)))
	if err != nil {
		t.Fatalf("编码 TailnetPeersReply 失败: %v", err)
	}
	want := `{"id":7,"result":{"peers":[{"name":"mac-mini","dnsName":"mac-mini.tail1234.ts.net","address":"100.88.1.3","online":true,"os":"macOS","direct":false,"relay":"hkg"}]}}`
	if string(raw) != want {
		t.Fatalf("TailnetPeersReply 编码不符: got %s want %s", raw, want)
	}
	inbound, err := DecodeServerFrame(raw)
	if err != nil || inbound.Frame == nil || inbound.Frame.Reply == nil {
		t.Fatalf("解码 TailnetPeersReply 失败: %v %+v", err, inbound)
	}
	reply := inbound.Frame.Reply
	if reply.Kind != ReplyKindTailnetPeers || reply.TailnetPeers == nil || len(reply.TailnetPeers.Peers) != 1 {
		t.Fatalf("解码结果不符: %+v", reply)
	}
	got := reply.TailnetPeers.Peers[0]
	if got.Name != "mac-mini" || got.DNSName != "mac-mini.tail1234.ts.net" || got.Address == nil || *got.Address != addr ||
		!got.Online || got.OS == nil || *got.OS != osName || got.Direct == nil || *got.Direct != direct || got.Relay == nil || *got.Relay != relay {
		t.Fatalf("往返字段不一致: %+v", got)
	}

	emptyRaw, err := json.Marshal(NewReplyFrame(8, TailnetPeersReply(nil)))
	if err != nil {
		t.Fatalf("编码空 TailnetPeersReply 失败: %v", err)
	}
	if string(emptyRaw) != `{"id":8,"result":{"peers":[]}}` {
		t.Fatalf("空列表应编码为 []: got %s", emptyRaw)
	}
}

func TestDispatchTaskBoardChainJSONCompat(t *testing.T) {
	// 1. 不设协作链字段时应省略，不污染普通任务 JSON
	plain := DispatchTask{
		ID:        "t-plain",
		BotID:     "b1",
		BotName:   "Lulu",
		Prompt:    "hi",
		CreatedAt: NowTimestamp(),
		Status:    TaskStatusRunning,
	}
	plainRaw, err := json.Marshal(plain)
	if err != nil {
		t.Fatalf("普通 DispatchTask 编码失败: %v", err)
	}
	plainJSON := string(plainRaw)
	for _, key := range []string{"rootTaskId", "parentTaskId", "relayDepth"} {
		if strings.Contains(plainJSON, key) {
			t.Fatalf("未设置协作链字段时不应输出 %s: %s", key, plainJSON)
		}
	}

	// 2. 设置协作链字段后往返保持一致
	root := "t-root"
	parent := "t-parent"
	chained := DispatchTask{
		ID:           "t-child",
		BotID:        "b2",
		BotName:      "Worker",
		Prompt:       "do work",
		RootTaskID:   &root,
		ParentTaskID: &parent,
		RelayDepth:   2,
		CreatedAt:    NowTimestamp(),
		Status:       TaskStatusRunning,
	}
	raw, err := json.Marshal(chained)
	if err != nil {
		t.Fatalf("协作 DispatchTask 编码失败: %v", err)
	}
	var back DispatchTask
	if err := json.Unmarshal(raw, &back); err != nil {
		t.Fatalf("协作 DispatchTask 解码失败: %v", err)
	}
	if back.RootTaskID == nil || *back.RootTaskID != root ||
		back.ParentTaskID == nil || *back.ParentTaskID != parent ||
		back.RelayDepth != 2 {
		t.Fatalf("协作链字段往返不一致: %+v", back)
	}

	// 3. 旧版 JSON 缺省这些字段可正常解码
	legacy := `{"id":"t-old","botId":"b1","botName":"Lulu","prompt":"old","createdAt":"2026-12-15T09:40:01Z","status":"completed"}`
	var legacyTask DispatchTask
	if err := json.Unmarshal([]byte(legacy), &legacyTask); err != nil {
		t.Fatalf("旧版 DispatchTask JSON 解码失败: %v", err)
	}
	if legacyTask.RootTaskID != nil || legacyTask.ParentTaskID != nil || legacyTask.RelayDepth != 0 {
		t.Fatalf("旧版任务协作链字段应为零值: %+v", legacyTask)
	}
}
