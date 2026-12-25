package engine

import (
	"context"
	"io"
	"strings"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

func TestRefreshCodexUsage(t *testing.T) {
	eng, st := newAuditEngine(t)
	bot := protocol.Bot{ID: "luke", Name: "Luke", AgentID: "codex", WorkspacePath: t.TempDir(), HerdrSessionName: "luke"}
	if err := st.UpsertBot(bot); err != nil {
		t.Fatal(err)
	}
	eng.doSync(func() { eng.reloadLocked(false) })
	response := `{"id":2,"result":{"rateLimits":{"primary":{"usedPercent":0,"windowDurationMins":300,"resetsAt":1798226689},"secondary":{"usedPercent":26,"windowDurationMins":10080,"resetsAt":1798370626}}}}`
	eng.modelStdioRunner = func(_ context.Context, argv []string, _ time.Duration, interact func(io.Writer, io.Reader) error) error {
		if strings.Join(argv, " ") != "codex app-server" {
			t.Fatalf("错误命令 %v", argv)
		}
		var requests strings.Builder
		err := interact(&requests, strings.NewReader(`{"id":1,"result":{}}`+"\n"+response+"\n"))
		if !strings.Contains(requests.String(), `"method":"account/rateLimits/read"`) {
			t.Fatalf("未查询配额: %s", requests.String())
		}
		return err
	}
	eng.refreshBotUsage(context.Background(), bot.ID)
	var u protocol.BotUsage
	eng.doSync(func() { u = eng.botUsages[bot.ID] })
	if u.FiveHourUsedPercent == nil || *u.FiveHourUsedPercent != 0 || u.SevenDayUsedPercent == nil || *u.SevenDayUsedPercent != 26 || u.FiveHourResetsAt == nil || u.FiveHourResetsAt.Time.Unix() != 1798226689 || u.SevenDayResetsAt == nil || u.SevenDayResetsAt.Time.Unix() != 1798370626 {
		t.Fatalf("Codex 用量未正确更新: %+v", u)
	}
	response = `{"id":2,"error":{"code":-1,"message":"offline"}}`
	eng.refreshBotUsage(context.Background(), bot.ID)
	eng.doSync(func() { u = eng.botUsages[bot.ID] })
	if u.SevenDayUsedPercent == nil || *u.SevenDayUsedPercent != 26 {
		t.Fatal("请求失败时不应清空已有用量")
	}
}

func TestCodexUsageWeeklyOnly(t *testing.T) {
	data := []byte(`{"rateLimitsByLimitId":{"codex":{"primary":{"usedPercent":43,"windowDurationMins":10080},"secondary":{"usedPercent":80,"windowDurationMins":60}}}}`)
	u := parseCodexUsage(data, time.Now())
	if u == nil || u.FiveHourUsedPercent != nil || u.SevenDayUsedPercent == nil || *u.SevenDayUsedPercent != 43 {
		t.Fatalf("周配额解析错误: %+v", u)
	}
}
