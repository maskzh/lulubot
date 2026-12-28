package notify

import (
	"context"
	"crypto/aes"
	"crypto/cipher"
	"encoding/base64"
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
	}, nil)
	if p.Title != "Lulu · 研发群" || p.Subtitle != "" || p.Body != "已完成 部署" || p.Group != "grp-1" || p.Level != "active" || p.URL != "lulubot://open?conversation=grp-1" {
		t.Fatalf("reply payload 不符: %+v", p)
	}

	// 2. 主动推送（带 label 与无 label）
	p = BuildBarkPayload("Lulu", "", "bot-1", protocol.BotNotificationKind{
		Kind:    protocol.NotifyKindProactivePost,
		Label:   strPtr("定时任务 · 早报"),
		Summary: strPtr("今日摘要"),
	}, nil)
	if p.Title != "Lulu" || p.Subtitle != "定时任务 · 早报" || p.Body != "今日摘要" || p.Level != "active" {
		t.Fatalf("proactivePost (带 label) payload 不符: %+v", p)
	}
	p = BuildBarkPayload("Lulu", "", "bot-1", protocol.BotNotificationKind{
		Kind:    protocol.NotifyKindProactivePost,
		Summary: strPtr("提醒内容"),
	}, nil)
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
		got := BuildBarkPayload("Lulu", "", "bot/a b", tc.kind, nil)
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

func TestBuildBarkPayloadProjectContext(t *testing.T) {
	strPtr := func(s string) *string { return &s }
	project := &BarkProjectContext{ProjectID: "prj/1", ProjectName: "龙虾项目", ConversationTitle: "修复通知"}

	// 普通回复：标题为项目名 · Bot 名，无状态副标题时展示会话标题
	p := BuildBarkPayload("Lulu", "修复通知", "thread/1", protocol.BotNotificationKind{
		Kind:    protocol.NotifyKindReply,
		Summary: strPtr("已完成"),
	}, project)
	if p.Title != "龙虾项目 · Lulu" || p.Subtitle != "修复通知" || p.Group != "prj/1" {
		t.Fatalf("项目回复标题/副标题/分组不符: %+v", p)
	}
	if p.URL != "lulubot://open?conversation=thread%2F1&project=prj%2F1" {
		t.Fatalf("项目深链不符: %q", p.URL)
	}

	// 状态类通知：保留状态副标题，不被会话标题覆盖
	q := BuildBarkPayload("Lulu", "修复通知", "thread-1", protocol.BotNotificationKind{
		Kind:  protocol.NotifyKindQuestion,
		Title: strPtr("选哪个方案"),
	}, project)
	if q.Title != "龙虾项目 · Lulu" || q.Subtitle != "需要你回答" || q.Group != "prj/1" {
		t.Fatalf("项目阻塞提问载荷不符: %+v", q)
	}

	// 仅项目上下文（无会话键）：生成仅项目深链
	only := BuildBarkPayload("Lulu", "", "", protocol.BotNotificationKind{
		Kind:    protocol.NotifyKindReply,
		Summary: strPtr("已完成"),
	}, project)
	if only.URL != "lulubot://open?project=prj%2F1" {
		t.Fatalf("仅项目深链不符: %q", only.URL)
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

func TestBarkEncryptionOfficialVectorAndRoundTrip(t *testing.T) {
	// 对齐 Bark 官方文档 AES-128-CBC 示例向量
	const (
		officialJSON       = `{"body": "test", "sound": "birdsong"}`
		officialKey        = "re4I8sCm50W95RBo"
		officialIV         = "0e201d7dba3272b9"
		officialCiphertext = "BN7PDMlYJWyVQzZAnUl8ihP/zgHC2eOkU83u8sGSDrquTGM2F6mKLx556RgQVLK0"
	)
	got, err := EncryptBarkPayload([]byte(officialJSON), officialKey, officialIV)
	if err != nil {
		t.Fatalf("官方向量加密失败: %v", err)
	}
	if got != officialCiphertext {
		t.Fatalf("官方向量密文不匹配:\n got=%q\nwant=%q", got, officialCiphertext)
	}

	if err := ValidateBarkEncryptionKey("short-key"); err == nil {
		t.Fatalf("非法长度密钥应校验失败")
	}

	// 验证 AES-128 / 192 / 256 经 HTTP 发送后均不含明文且可正常解密还原
	keys := []string{
		"1234567890abcdef",
		"1234567890abcdef12345678",
		"1234567890abcdef1234567890abcdef",
	}
	for _, key := range keys {
		var rawBody string
		var encReq barkEncryptedRequest
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			var buf strings.Builder
			b := make([]byte, 4096)
			n, _ := r.Body.Read(b)
			buf.Write(b[:n])
			rawBody = buf.String()
			if err := json.Unmarshal([]byte(rawBody), &encReq); err != nil {
				w.WriteHeader(http.StatusBadRequest)
				return
			}
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte(`{"code":200,"message":"success"}`))
		}))

		sender := NewBarkSender(srv.Client())
		want := BarkPayload{
			Title:    "Lumi",
			Subtitle: "加密测试",
			Body:     "这是一条敏感通知正文",
			Group:    "bot-1",
			Level:    barkLevelActive,
			URL:      "lulubot://open?conversation=bot-1",
		}
		err := sender.SendWithKey(context.Background(), srv.URL+"/devKey", want, key)
		srv.Close()
		if err != nil {
			t.Fatalf("key(%d) 加密推送失败: %v", len(key), err)
		}
		if strings.Contains(rawBody, "敏感通知正文") || strings.Contains(rawBody, "Lumi") {
			t.Fatalf("key(%d) 请求体泄露明文: %s", len(key), rawBody)
		}
		if len(encReq.IV) != aes.BlockSize || encReq.Ciphertext == "" {
			t.Fatalf("key(%d) 加密请求体字段不完整: %+v", len(key), encReq)
		}

		// 用同一把 key + iv 解密还原并比对
		cipherBytes, err := base64.StdEncoding.DecodeString(encReq.Ciphertext)
		if err != nil {
			t.Fatalf("Base64 解码失败: %v", err)
		}
		block, err := aes.NewCipher([]byte(key))
		if err != nil {
			t.Fatalf("创建 AES 解密器失败: %v", err)
		}
		plain := make([]byte, len(cipherBytes))
		cipher.NewCBCDecrypter(block, []byte(encReq.IV)).CryptBlocks(plain, cipherBytes)
		padLen := int(plain[len(plain)-1])
		plain = plain[:len(plain)-padLen]

		var decoded BarkPayload
		if err := json.Unmarshal(plain, &decoded); err != nil {
			t.Fatalf("解密后 JSON 解析失败: %v", err)
		}
		if decoded != want {
			t.Fatalf("key(%d) 解密结果不符:\n got=%+v\nwant=%+v", len(key), decoded, want)
		}
	}
}
