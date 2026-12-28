package protocol

import (
	"encoding/json"
	"strings"
	"testing"
)

func TestIsSystemBackgroundProjectSchedule(t *testing.T) {
	projectID := "prj-1"
	empty := ""
	cases := []struct {
		name string
		th   Thread
		want bool
	}{
		{"非项目定时", Thread{Kind: ThreadKindSchedule}, true},
		{"空项目定时", Thread{Kind: ThreadKindSchedule, ProjectID: &empty}, true},
		{"项目定时", Thread{Kind: ThreadKindSchedule, ProjectID: &projectID}, false},
		{"非项目派单", Thread{Kind: ThreadKindDispatch}, true},
		{"项目派单", Thread{Kind: ThreadKindDispatch, ProjectID: &projectID}, false},
		{"用户会话", Thread{Kind: ThreadKindUser}, false},
	}
	for _, tc := range cases {
		if got := tc.th.IsSystemBackground(); got != tc.want {
			t.Fatalf("%s IsSystemBackground=%v want=%v", tc.name, got, tc.want)
		}
	}
}

func TestBotScheduleProjectIDJSON(t *testing.T) {
	raw := `{"id":"sched-p","botId":"b1","projectId":"prj-1","name":"项目任务","kind":{"type":"cron","expression":"0 9 * * *"},"prompt":"执行"}`
	var sc BotSchedule
	if err := json.Unmarshal([]byte(raw), &sc); err != nil {
		t.Fatalf("解码项目定时任务失败: %v", err)
	}
	if sc.ProjectIDValue() != "prj-1" {
		t.Fatalf("projectId 未解码: %+v", sc.ProjectID)
	}
	data, err := json.Marshal(sc)
	if err != nil {
		t.Fatalf("编码失败: %v", err)
	}
	if !strings.Contains(string(data), `"projectId":"prj-1"`) {
		t.Fatalf("编码应包含 projectId: %s", data)
	}
	var legacy BotSchedule
	if err := json.Unmarshal([]byte(`{"id":"sched-b","botId":"b1","name":"Bot任务","kind":{"type":"cron","expression":"0 9 * * *"},"prompt":"执行"}`), &legacy); err != nil {
		t.Fatalf("解码 Bot 级定时任务失败: %v", err)
	}
	if legacy.ProjectIDValue() != "" {
		t.Fatalf("Bot 级任务 projectId 应为空")
	}
}
