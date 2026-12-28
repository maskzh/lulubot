package notify

import (
	"bytes"
	"context"
	"crypto/aes"
	"crypto/cipher"
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"regexp"
	"strings"
	"time"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// Bark 推送配置与文案常量。
const (
	// DefaultBarkTimeout 单次 Bark HTTP 推送的默认超时时间。
	DefaultBarkTimeout = 8 * time.Second
	// maxBodyRunes Bark 通知正文摘要的最大字符数（按 Unicode 码点计数）。
	maxBodyRunes = 140
	// barkLevelActive 普通活跃通知级别（用于正式回复与主动推送）。
	barkLevelActive = "active"
	// barkLevelTimeSensitive 时效性通知级别（用于失败、阻塞、提问、定时任务异常等需及时处理的事件）。
	barkLevelTimeSensitive = "timeSensitive"
	// deepLinkConversationPrefix 点击通知直达 iOS 客户端指定会话的深链前缀。
	deepLinkConversationPrefix = "lulubot://open?conversation="
	// deepLinkProjectQueryPrefix 在会话深链后追加项目上下文参数的查询前缀。
	deepLinkProjectQueryPrefix = "&project="
	// deepLinkProjectOnlyPrefix 仅携带项目 ID 的项目深链前缀。
	deepLinkProjectOnlyPrefix = "lulubot://open?project="
	// barkMaskedSegment 脱敏后替换 Bark URL 路径段（含 device key）的占位符。
	barkMaskedSegment = "***"
	// maxErrorResponseBytes 读取失败响应体的最大字节数，避免超大响应体占内存。
	maxErrorResponseBytes = 512
	// barkTestTitle 测试推送的默认标题。
	barkTestTitle = "Lulu Bot"
	// barkTestSubtitle 测试推送的副标题。
	barkTestSubtitle = "测试推送"
	// barkTestBody 测试推送的正文。
	barkTestBody = "Bark 推送配置正常，未在电脑或手机前台查看会话时将通过此通道提醒你。"
	// barkEncryptionIVRawBytes 随机 IV 的原始随机字节数（hex 编码后为 16 字节 ASCII，匹配 AES 块大小）。
	barkEncryptionIVRawBytes = 8
	// barkAES128KeyLen AES-128-CBC 密钥字节长度。
	barkAES128KeyLen = 16
	// barkAES192KeyLen AES-192-CBC 密钥字节长度。
	barkAES192KeyLen = 24
	// barkAES256KeyLen AES-256-CBC 密钥字节长度。
	barkAES256KeyLen = 32
)

var (
	reCodeFence     = regexp.MustCompile("```[^\\n]*")
	reMarkdownLink  = regexp.MustCompile(`\[([^\]]+)\]\([^\)]+\)`)
	reBlockPrefix   = regexp.MustCompile(`(?m)^\s*(#{1,6}\s+|>\s+|[-*+]\s+|\d+\.\s+)`)
	reInlineMarkers = regexp.MustCompile("[`*_~]+")
)

// BarkPayload 发送给 Bark POST JSON API 的请求体。
type BarkPayload struct {
	Title    string `json:"title"`
	Subtitle string `json:"subtitle,omitempty"`
	Body     string `json:"body"`
	Group    string `json:"group,omitempty"`
	Level    string `json:"level,omitempty"`
	URL      string `json:"url,omitempty"`
}

// BarkSender 封装 Bark HTTP POST JSON 推送客户端。
type BarkSender struct {
	client *http.Client
}

// NewBarkSender 创建 Bark 推送器；client 为 nil 时使用默认短超时 HTTP 客户端。
func NewBarkSender(client *http.Client) *BarkSender {
	if client == nil {
		client = &http.Client{Timeout: DefaultBarkTimeout}
	}
	return &BarkSender{client: client}
}

// NormalizeBarkURL 规范化 Bark 推送地址：去除首尾空白与末尾多余斜杠，并校验 http/https 协议与主机名。
func NormalizeBarkURL(raw string) (string, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return "", errors.New("Bark 推送地址不能为空")
	}
	normalized := strings.TrimRight(trimmed, "/")
	parsed, err := url.Parse(normalized)
	if err != nil {
		return "", errors.New("Bark 推送地址格式无效")
	}
	scheme := strings.ToLower(parsed.Scheme)
	if scheme != "http" && scheme != "https" {
		return "", errors.New("Bark 推送地址必须以 http:// 或 https:// 开头")
	}
	if strings.TrimSpace(parsed.Host) == "" {
		return "", errors.New("Bark 推送地址缺少主机名")
	}
	return normalized, nil
}

// MaskBarkURL 对 Bark 地址脱敏，隐藏路径中的 device key 与查询参数，供日志与错误提示安全使用。
func MaskBarkURL(raw string) string {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return ""
	}
	parsed, err := url.Parse(trimmed)
	if err != nil || parsed.Scheme == "" || parsed.Host == "" {
		return barkMaskedSegment
	}
	path := strings.Trim(parsed.Path, "/")
	if path == "" {
		return fmt.Sprintf("%s://%s", parsed.Scheme, parsed.Host)
	}
	segments := strings.Split(path, "/")
	for i := range segments {
		if segments[i] != "" {
			segments[i] = barkMaskedSegment
		}
	}
	return fmt.Sprintf("%s://%s/%s", parsed.Scheme, parsed.Host, strings.Join(segments, "/"))
}

// PlainPreview 剥离常见 Markdown 标记并折叠空白，按最大字符数截断生成干净的通知摘要。
func PlainPreview(markdown string, limit int) string {
	if limit <= 0 {
		return ""
	}
	text := reCodeFence.ReplaceAllString(markdown, " ")
	text = reMarkdownLink.ReplaceAllString(text, "$1")
	text = reBlockPrefix.ReplaceAllString(text, "")
	text = reInlineMarkers.ReplaceAllString(text, "")
	collapsed := strings.Join(strings.Fields(text), " ")
	runes := []rune(collapsed)
	if len(runes) <= limit {
		return collapsed
	}
	return string(runes[:limit]) + "…"
}

// BarkProjectContext 项目会话通知的项目上下文（用于标题、分组与深链路由）。
type BarkProjectContext struct {
	// ProjectID 会话所属项目 ID。
	ProjectID string
	// ProjectName 会话所属项目展示名。
	ProjectName string
	// ConversationTitle 项目会话标题（无状态副标题时作为副标题展示）。
	ConversationTitle string
}

// BuildBarkPayload 根据通知类型、Bot/群聊名称、会话键与可选项目上下文构造标准 Bark 推送载荷。
func BuildBarkPayload(botName, groupName, conversationKey string, kind protocol.BotNotificationKind, project *BarkProjectContext) BarkPayload {
	title := strings.TrimSpace(botName)
	if title == "" {
		title = barkTestTitle
	}
	if project != nil && strings.TrimSpace(project.ProjectID) != "" {
		if pn := strings.TrimSpace(project.ProjectName); pn != "" {
			title = pn + " · " + title
		}
	} else if gn := strings.TrimSpace(groupName); gn != "" {
		title = title + " · " + gn
	}

	var subtitle, body, level string
	switch kind.Kind {
	case protocol.NotifyKindReply:
		level = barkLevelActive
		body = PlainPreview(derefString(kind.Summary), maxBodyRunes)
		if body == "" {
			body = "已完成回复"
		}

	case protocol.NotifyKindProactivePost:
		level = barkLevelActive
		label := strings.TrimSpace(derefString(kind.Label))
		if label != "" {
			subtitle = label
		} else {
			subtitle = "主动推送"
		}
		body = PlainPreview(derefString(kind.Summary), maxBodyRunes)
		if body == "" {
			body = "收到一条新消息"
		}

	case protocol.NotifyKindTaskFailed:
		level = barkLevelTimeSensitive
		subtitle = "任务执行失败"
		body = PlainPreview(derefString(kind.Reason), maxBodyRunes)
		if body == "" {
			body = "请打开对话查看详情并重试"
		}

	case protocol.NotifyKindQuestion:
		level = barkLevelTimeSensitive
		subtitle = "需要你回答"
		body = PlainPreview(derefString(kind.Title), maxBodyRunes)
		if body == "" {
			body = "有一个待作答的问题"
		}

	case protocol.NotifyKindBlocked:
		level = barkLevelTimeSensitive
		subtitle = blockedSubtitle(kind.Prompt, false)
		msg := ""
		if kind.Prompt != nil {
			msg = derefString(kind.Prompt.Message)
		}
		body = PlainPreview(msg, maxBodyRunes)
		if body == "" {
			body = "请打开对话或终端确认后继续"
		}

	case protocol.NotifyKindSubagentBlocked:
		level = barkLevelTimeSensitive
		name := strings.TrimSpace(derefString(kind.SubagentName))
		subtitle = fmt.Sprintf("子代理「%s」等待处理", name)
		body = PlainPreview(derefString(kind.Message), maxBodyRunes)
		if body == "" {
			body = "请打开对话或终端查看子代理状态"
		}

	case protocol.NotifyKindScheduleFailed:
		level = barkLevelTimeSensitive
		name := strings.TrimSpace(derefString(kind.ScheduleName))
		subtitle = fmt.Sprintf("定时任务「%s」触发失败", name)
		body = PlainPreview(derefString(kind.Reason), maxBodyRunes)
		if body == "" {
			body = "请打开详情查看定时任务状态"
		}

	case protocol.NotifyKindScheduleSessionBlocked:
		level = barkLevelTimeSensitive
		subtitle = blockedSubtitle(kind.Prompt, true)
		msg := ""
		if kind.Prompt != nil {
			msg = derefString(kind.Prompt.Message)
		}
		body = PlainPreview(msg, maxBodyRunes)
		if body == "" {
			body = "请打开后台定时会话终端确认后继续"
		}

	case protocol.NotifyKindScheduleSessionError:
		level = barkLevelTimeSensitive
		subtitle = "后台定时会话异常"
		body = PlainPreview(derefString(kind.Message), maxBodyRunes)
		if body == "" {
			body = "请打开后台定时会话终端排查原因"
		}

	default:
		level = barkLevelActive
		body = PlainPreview(derefString(kind.Summary), maxBodyRunes)
		if body == "" {
			body = "收到一条新提醒"
		}
	}

	if project != nil && strings.TrimSpace(project.ProjectID) != "" && strings.TrimSpace(subtitle) == "" {
		subtitle = strings.TrimSpace(project.ConversationTitle)
	}

	var deepLink string
	key := strings.TrimSpace(conversationKey)
	group := key
	if project != nil && strings.TrimSpace(project.ProjectID) != "" {
		projectID := strings.TrimSpace(project.ProjectID)
		group = projectID
		if key != "" {
			deepLink = deepLinkConversationPrefix + url.QueryEscape(key) + deepLinkProjectQueryPrefix + url.QueryEscape(projectID)
		} else {
			deepLink = deepLinkProjectOnlyPrefix + url.QueryEscape(projectID)
		}
	} else if key != "" {
		deepLink = deepLinkConversationPrefix + url.QueryEscape(key)
	}

	return BarkPayload{
		Title:    title,
		Subtitle: subtitle,
		Body:     body,
		Group:    group,
		Level:    level,
		URL:      deepLink,
	}
}

func blockedSubtitle(prompt *protocol.BotBlockedPrompt, isScheduleSession bool) string {
	kind := ""
	if prompt != nil {
		kind = prompt.Kind
	}
	if isScheduleSession {
		switch kind {
		case protocol.BlockedKindPermission:
			return "后台定时会话等待批准操作"
		case protocol.BlockedKindAuth:
			return "后台定时会话需要登录或授权"
		case protocol.BlockedKindQuestion:
			return "后台定时会话等待你回应"
		default:
			return "后台定时会话等待处理"
		}
	}
	switch kind {
	case protocol.BlockedKindPermission:
		return "等待批准操作"
	case protocol.BlockedKindAuth:
		return "需要登录或授权"
	case protocol.BlockedKindQuestion:
		return "等待你回应"
	default:
		return "等待你处理"
	}
}

func derefString(p *string) string {
	if p == nil {
		return ""
	}
	return *p
}

// barkEncryptedRequest 发送给 Bark 加密推送接口的请求体。
type barkEncryptedRequest struct {
	Ciphertext string `json:"ciphertext"`
	IV         string `json:"iv"`
}

// ValidateBarkEncryptionKey 校验 Bark AES-CBC 加密密钥长度（空串视为不加密，非空须为 16/24/32 字节）。
func ValidateBarkEncryptionKey(key string) error {
	trimmed := strings.TrimSpace(key)
	if trimmed == "" {
		return nil
	}
	switch len(trimmed) {
	case barkAES128KeyLen, barkAES192KeyLen, barkAES256KeyLen:
		return nil
	default:
		return errors.New("Bark 加密密钥长度必须为 16、24 或 32 字节（对应 AES-128/192/256）")
	}
}

// EncryptBarkPayload 按 Bark 官方 AES-CBC + PKCS7 规范加密 JSON 明文并返回 Base64 密文。
func EncryptBarkPayload(plaintext []byte, key, iv string) (string, error) {
	if err := ValidateBarkEncryptionKey(key); err != nil {
		return "", err
	}
	if len(iv) != aes.BlockSize {
		return "", fmt.Errorf("Bark 加密 IV 长度必须为 %d 字节", aes.BlockSize)
	}
	block, err := aes.NewCipher([]byte(key))
	if err != nil {
		return "", fmt.Errorf("初始化 Bark AES 加密器失败：%w", err)
	}
	padded := pkcs7Pad(plaintext, aes.BlockSize)
	ciphertext := make([]byte, len(padded))
	cipher.NewCBCEncrypter(block, []byte(iv)).CryptBlocks(ciphertext, padded)
	return base64.StdEncoding.EncodeToString(ciphertext), nil
}

func pkcs7Pad(data []byte, blockSize int) []byte {
	padLen := blockSize - (len(data) % blockSize)
	out := make([]byte, len(data)+padLen)
	copy(out, data)
	for i := len(data); i < len(out); i++ {
		out[i] = byte(padLen)
	}
	return out
}

func generateBarkIV() (string, error) {
	raw := make([]byte, barkEncryptionIVRawBytes)
	if _, err := io.ReadFull(rand.Reader, raw); err != nil {
		return "", fmt.Errorf("生成 Bark 加密 IV 失败：%w", err)
	}
	return hex.EncodeToString(raw), nil
}

// Send 向规范化后的 Bark 地址 POST JSON 推送（明文）。错误消息仅含脱敏后的 URL。
func (s *BarkSender) Send(ctx context.Context, rawURL string, payload BarkPayload) error {
	return s.SendWithKey(ctx, rawURL, payload, "")
}

// SendWithKey 向规范化后的 Bark 地址 POST JSON 推送；encryptionKey 非空时使用 AES-CBC 加密发送。
func (s *BarkSender) SendWithKey(ctx context.Context, rawURL string, payload BarkPayload, encryptionKey string) error {
	endpoint, err := NormalizeBarkURL(rawURL)
	if err != nil {
		return err
	}
	masked := MaskBarkURL(endpoint)

	key := strings.TrimSpace(encryptionKey)
	if err := ValidateBarkEncryptionKey(key); err != nil {
		return err
	}

	bodyBytes, err := json.Marshal(payload)
	if err != nil {
		return fmt.Errorf("编码 Bark 推送载荷失败：%w", err)
	}
	if key != "" {
		iv, err := generateBarkIV()
		if err != nil {
			return err
		}
		ciphertext, err := EncryptBarkPayload(bodyBytes, key, iv)
		if err != nil {
			return err
		}
		bodyBytes, err = json.Marshal(barkEncryptedRequest{
			Ciphertext: ciphertext,
			IV:         iv,
		})
		if err != nil {
			return fmt.Errorf("编码 Bark 加密请求体失败：%w", err)
		}
	}

	req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(bodyBytes))
	if err != nil {
		return fmt.Errorf("构造 Bark 请求失败（%s）", masked)
	}
	req.Header.Set("Content-Type", "application/json; charset=utf-8")

	resp, err := s.client.Do(req)
	if err != nil {
		return fmt.Errorf("Bark 推送请求失败（%s）：%v", masked, sanitizeHTTPError(err, endpoint, masked))
	}
	defer resp.Body.Close()

	if resp.StatusCode < http.StatusOK || resp.StatusCode >= http.StatusMultipleChoices {
		snippet, _ := io.ReadAll(io.LimitReader(resp.Body, maxErrorResponseBytes))
		msg := strings.TrimSpace(string(snippet))
		if msg != "" {
			return fmt.Errorf("Bark 返回 HTTP %d（%s）：%s", resp.StatusCode, masked, msg)
		}
		return fmt.Errorf("Bark 返回 HTTP %d（%s）", resp.StatusCode, masked)
	}
	return nil
}

// SendTest 发送一条用于设置页校验连通性的明文测试推送。
func (s *BarkSender) SendTest(ctx context.Context, rawURL string) error {
	return s.SendTestWithKey(ctx, rawURL, "")
}

// SendTestWithKey 发送一条用于设置页校验连通性与加密配置的测试推送。
func (s *BarkSender) SendTestWithKey(ctx context.Context, rawURL, encryptionKey string) error {
	return s.SendWithKey(ctx, rawURL, BarkPayload{
		Title:    barkTestTitle,
		Subtitle: barkTestSubtitle,
		Body:     barkTestBody,
		Group:    "lulubot-test",
		Level:    barkLevelActive,
	}, encryptionKey)
}

// sanitizeHTTPError 防止 net/http 错误字符串带出原始 Bark URL（含 device key）。
func sanitizeHTTPError(err error, rawEndpoint, masked string) string {
	msg := err.Error()
	if rawEndpoint != "" {
		msg = strings.ReplaceAll(msg, rawEndpoint, masked)
	}
	return msg
}
