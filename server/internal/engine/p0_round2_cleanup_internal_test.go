package engine

import (
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/adapter"
	"github.com/maskzh/lulubot/server/internal/protocol"
)

func TestCleanupFingerprintAndOwnerValidity(t *testing.T) {
	eng, st := newAuditEngine(t)
	sid := "sid-1"
	bot := protocol.Bot{ID: "bot-clean", Name: "Clean", AgentID: "claude-code", HerdrSessionName: "bot-clean", SessionID: &sid}
	if err := st.UpsertBot(bot); err != nil {
		t.Fatalf("写入 Bot 失败: %v", err)
	}
	eng.doSync(func() { eng.reloadLocked(false) })

	base := pendingTerminalCleanup{OwnerBotID: bot.ID, ExpectedSessionID: adapter.EffectiveSessionID(bot)}
	if !eng.pendingCleanupOwnerValid(base) {
		t.Fatalf("归属与当前会话一致时待清理应有效")
	}
	stale := base
	stale.ExpectedSessionID = "other-session"
	if eng.pendingCleanupOwnerValid(stale) {
		t.Fatalf("会话已切换后旧待清理不应有效")
	}
	if eng.pendingCleanupOwnerValid(pendingTerminalCleanup{OwnerBotID: "missing", SubagentID: "sub-x"}) == false {
		t.Fatalf("子代理待清理不应因宿主 Bot 删除而失效")
	}

	created := protocol.NewTimestamp(time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC))
	since := protocol.NewTimestamp(time.Date(2026, 1, 1, 0, 1, 0, 0, time.UTC))
	addr := "addr-1"
	status := protocol.BotRuntimeStatus{Address: &addr, CreatedAt: &created, StatusSince: &since}
	fp := pendingTerminalCleanup{ExpectedLive: true, ExpectedAddress: addr, ExpectedCreatedAt: &created, ExpectedStatusSince: &since}
	if !statusMatchesCleanupFingerprint(status, fp) {
		t.Fatalf("终端指纹一致时应判定为同一终端")
	}
	newAddr := "addr-2"
	other := status
	other.Address = &newAddr
	if statusMatchesCleanupFingerprint(other, fp) {
		t.Fatalf("地址变化时不应误杀同名新会话")
	}
	later := protocol.NewTimestamp(created.Add(time.Second))
	other = status
	other.CreatedAt = &later
	if statusMatchesCleanupFingerprint(other, fp) {
		t.Fatalf("创建时间变化时不应误杀同名新会话")
	}
	laterSince := protocol.NewTimestamp(since.Add(time.Second))
	other = status
	other.StatusSince = &laterSince
	if statusMatchesCleanupFingerprint(other, fp) {
		t.Fatalf("状态时间变化时不应误杀同名新会话")
	}
}

func TestScheduleStopTargetCurrentCheck(t *testing.T) {
	eng, st := newAuditEngine(t)
	bot := protocol.Bot{ID: "bot-sched", Name: "Sched", AgentID: "claude-code", HerdrSessionName: "bot-sched"}
	if err := st.UpsertBot(bot); err != nil {
		t.Fatalf("写入 Bot 失败: %v", err)
	}
	sched := protocol.BotSchedule{ID: "sched-1", BotID: bot.ID, Name: "定时", Prompt: "p", SessionMode: protocol.ScheduleSessionIsolated, SessionEpoch: 1, Enabled: true}
	eng.doSync(func() {
		eng.reloadLocked(false)
		eng.schedules = []protocol.BotSchedule{sched}
		if !eng.isScheduleStopTargetCurrentLocked(sched.ID, bot.ID, 1) {
			t.Fatalf("计划、Bot 与代次均未变化时应允许回填状态")
		}
		changedEpoch := sched
		changedEpoch.SessionEpoch = 2
		eng.schedules = []protocol.BotSchedule{changedEpoch}
		if eng.isScheduleStopTargetCurrentLocked(sched.ID, bot.ID, 1) {
			t.Fatalf("停止期间计划已轮换时不得回填旧状态")
		}
		mainMode := sched
		mainMode.SessionMode = protocol.ScheduleSessionMain
		eng.schedules = []protocol.BotSchedule{mainMode}
		if eng.isScheduleStopTargetCurrentLocked(sched.ID, bot.ID, 1) {
			t.Fatalf("计划模式已变更时不得回填旧状态")
		}
		eng.schedules = nil
		if eng.isScheduleStopTargetCurrentLocked(sched.ID, bot.ID, 1) {
			t.Fatalf("计划已删除时不得回填旧状态")
		}
	})
}
