package notify

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

func TestNormalizeAndMaskBarkURL(t *testing.T) {
	got, err := NormalizeBarkURL("  https://bark-worker.maskzh.workers.dev/secretKey123///  ")
	if err != nil {
		t.Fatalf("合法 URL 规范化失败: %v", err)
	}
	if got != "https://bark-worker.maskzh.workers.dev/secretKey123" {
		t.Fatalf("规范化结果不符: %q", got)
	}

	masked := MaskBarkURL("https://bark-worker.maskzh.workers.dev/secretKey123/extra?sound=bell")
	if strings.Contains(masked, "secretKey123") || strings.Contains(masked, "sound=bell") {
		t.Fatalf("脱敏后仍泄露敏感内容: %q", masked)
	}
	if masked != "https://bark-worker.maskzh.workers.dev/***/***" {
		t.Fatalf("脱敏格式不符: %q", masked)
	}

	for _, invalid := range []string{"", "   ", "ftp://example.com/key", "https:///only-path"} {
		if _, err := NormalizeBarkURL(invalid); err == nil {
			t.Fatalf("非法地址 %q 应返回错误", invalid)
		}
	}
}

func TestPlainPreviewStripsMarkdownAndTruncates(t *testing.T) {
	md := "# 标题\n\n- **加粗** 与 `代码` 以及 [链接](https://example.com)\n```go\nfmt.Println(1)\n```\n> 引用"
	got := PlainPreview(md, 140)
	if strings.Contains(got, "#") || strings.Contains(got, "**") || strings.Contains(got, "`") || strings.Contains(got, "https://") {
		t.Fatalf("未正确剥离 Markdown: %q", got)
	}
	if !strings.Contains(got, "标题") || !strings.Contains(got, "加粗") || !strings.Contains(got, "链接") {
		t.Fatalf("核心内容丢失: %q", got)
	}

	long := strings.Repeat("你", 160)
	truncated := PlainPreview(long, 140)
	if len([]rune(truncated)) != 141 || !strings.HasSuffix(truncated, "…") {
		t.Fatalf("超长文本未按 140 字符截断: runeLen=%d value=%q", len([]rune(truncated)), truncated)
	}
}

func TestBuildBarkPayloadAllKinds(t *testing.T) {
	strPtr := func(s string) *string { return &s }

	// 1. 群聊回复
	p := BuildBarkPayload("Lulu", "研发群", "grp-1", protocol.BotNotificationKind{
		Kind:    protocol.NotifyKindReply,
		Summary: strPtr("**已完成** 部署"),
	})
	if p.Title != "Lulu · 研发群" || p.Subtitle != "" || p.Body != "已完成 部署" || p.Group != "grp-1" || p.Level != "active" || p.URL != "lulubot://open?conversation=grp-1" {
		t.Fatalf("reply payload 不符: %+v", p)
	}

	// 2. 主动推送（带 label 与无 label）
	p = BuildBarkPayload("Lulu", "", "bot-1", protocol.BotNotificationKind{
		Kind:    protocol.NotifyKindProactivePost,
		Label:   strPtr("定时任务 · 早报"),
		Summary: strPtr("今日摘要"),
	})
	if p.Title != "Lulu" || p.Subtitle != "定时任务 · 早报" || p.Body != "今日摘要" || p.Level != "active" {
		t.Fatalf("proactivePost (带 label) payload 不符: %+v", p)
	}
	p = BuildBarkPayload("Lulu", "", "bot-1", protocol.BotNotificationKind{
		Kind:    protocol.NotifyKindProactivePost,
		Summary: strPtr("提醒内容"),
	})
	if p.Subtitle != "主动推送" || p.Level != "active" {
		t.Fatalf("proactivePost (无 label) payload 不符: %+v", p)
	}

	// 3. 全部时效性通知类型均使用 timeSensitive
	cases := []struct {
		name         string
		kind         protocol.BotNotificationKind
		wantSubtitle string
	}{
		{
			name:         "taskFailed",
			kind:         protocol.BotNotificationKind{Kind: protocol.NotifyKindTaskFailed, Reason: strPtr("超时")},
			wantSubtitle: "任务执行失败",
		},
		{
			name:         "question",
			kind:         protocol.BotNotificationKind{Kind: protocol.NotifyKindQuestion, Title: strPtr("请选择分支")},
			wantSubtitle: "需要你回答",
		},
		{
			name: "blocked",
			kind: protocol.BotNotificationKind{
				Kind:   protocol.NotifyKindBlocked,
				Prompt: &protocol.BotBlockedPrompt{Kind: protocol.BlockedKindPermission, Message: strPtr("运行命令")},
			},
			wantSubtitle: "等待批准操作",
		},
		{
			name:         "subagentBlocked",
			kind:         protocol.BotNotificationKind{Kind: protocol.NotifyKindSubagentBlocked, SubagentName: strPtr("coder-1")},
			wantSubtitle: "子代理「coder-1」等待处理",
		},
		{
			name:         "scheduleFailed",
			kind:         protocol.BotNotificationKind{Kind: protocol.NotifyKindScheduleFailed, ScheduleID: strPtr("s1"), ScheduleName: strPtr("早报")},
			wantSubtitle: "定时任务「早报」触发失败",
		},
		{
			name: "scheduleSessionBlocked",
			kind: protocol.BotNotificationKind{
				Kind:   protocol.NotifyKindScheduleSessionBlocked,
				Prompt: &protocol.BotBlockedPrompt{Kind: protocol.BlockedKindAuth},
			},
			wantSubtitle: "后台定时会话需要登录或授权",
		},
		{
			name:         "scheduleSessionError",
			kind:         protocol.BotNotificationKind{Kind: protocol.NotifyKindScheduleSessionError, Message: strPtr("quota exceeded")},
			wantSubtitle: "后台定时会话异常",
		},
	}
	for _, tc := range cases {
		got := BuildBarkPayload("Lulu", "", "bot/a b", tc.kind)
		if got.Level != "timeSensitive" {
			t.Fatalf("%s level 应为 timeSensitive，实际 %q", tc.name, got.Level)
		}
		if got.Subtitle != tc.wantSubtitle {
			t.Fatalf("%s subtitle 不符: got=%q want=%q", tc.name, got.Subtitle, tc.wantSubtitle)
		}
		if got.URL != "lulubot://open?conversation=bot%2Fa+b" {
			t.Fatalf("%s url 未正确编码: %q", tc.name, got.URL)
		}
	}
}

func TestBarkSenderMockHTTP(t *testing.T) {
	var received BarkPayload
	var contentType string
	var hits atomic.Int32

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits.Add(1)
		contentType = r.Header.Get("Content-Type")
		if r.Method != http.MethodPost {
			w.WriteHeader(http.StatusMethodNotAllowed)
			return
		}
		if err := json.NewDecoder(r.Body).Decode(&received); err != nil {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		if strings.HasSuffix(r.URL.Path, "/failKey") {
			w.WriteHeader(http.StatusUnauthorized)
			_, _ = w.Write([]byte("invalid key"))
			return
		}
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(`{"code":200,"message":"success"}`))
	}))
	defer srv.Close()

	sender := NewBarkSender(srv.Client())
	if err := sender.SendTest(context.Background(), srv.URL+"/mySecretDeviceKey///"); err != nil {
		t.Fatalf("SendTest 应成功: %v", err)
	}
	if hits.Load() != 1 || !strings.Contains(contentType, "application/json") || received.Title != "Lulu Bot" {
		t.Fatalf("mock 请求校验失败: hits=%d ct=%q payload=%+v", hits.Load(), contentType, received)
	}

	err := sender.SendTest(context.Background(), srv.URL+"/failKey")
	if err == nil {
		t.Fatalf("HTTP 401 应返回错误")
	}
	if strings.Contains(err.Error(), "failKey") {
		t.Fatalf("错误消息泄露了原始 key: %q", err.Error())
	}
}
