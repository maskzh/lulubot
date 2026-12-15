package im

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// 飞书 OpenAPI 客户端与 Markdown 卡片格式化常量。
const (
	// FeishuMaxChunkCharacters 飞书交互卡片单条消息安全字符上限（官方约 30KB，预留 JSON 包装余量）。
	FeishuMaxChunkCharacters = 8_000
	// feishuCardImageScaleType 飞书 2.0 卡片图片缩放模式（水平铺满容器宽度）。
	feishuCardImageScaleType = "fit_horizontal"
	// feishuTokenRefreshLead Token 提前刷新窗口。
	feishuTokenRefreshLead = 300 * time.Second
	// feishuTokenMinTTL Token 缓存最小有效时间。
	feishuTokenMinTTL = 60 * time.Second
	// feishuDefaultTokenExpire 服务端未返回 expire 字段时的默认有效期（秒）。
	feishuDefaultTokenExpire = 7200
	// feishuDefaultPingInterval 服务端未下发心跳间隔时的兜底值。
	feishuDefaultPingInterval = 120 * time.Second
	// feishuMinPingInterval 心跳间隔下限。
	feishuMinPingInterval = 15 * time.Second
	// feishuRequestTimeout 普通 OpenAPI 请求默认超时时间。
	feishuRequestTimeout = 30 * time.Second
	// feishuUploadTimeout 图片上传请求超时时间。
	feishuUploadTimeout = 60 * time.Second
	// feishuUploadImageTypeMessage 飞书消息图片上传类型字段值。
	feishuUploadImageTypeMessage = "message"
	// feishuMaxAPIResponseBytes 普通 JSON 接口响应体读取保护上限（8 MiB）。
	feishuMaxAPIResponseBytes = 8 << 20
	// feishuMaxMediaDownloadBytes 媒体文件下载读取保护上限（64 MiB）。
	feishuMaxMediaDownloadBytes = 64 << 20
	// feishuTempSubdir 下载飞书附件使用的默认临时子目录名。
	feishuTempSubdir = "lulubot-im-feishu"
)

// standaloneFeishuImageRegex 匹配独占一行的飞书图片 Markdown：![alt](img_xxx)。
var standaloneFeishuImageRegex = regexp.MustCompile(`^\s*!\[([^\]]*)\]\((img_[^\s)]+)\)\s*$`)

// FeishuBotInfo 飞书机器人自身元信息（GET /open-apis/bot/v3/info）。
type FeishuBotInfo struct {
	AppName string
	OpenID  string
}

// FeishuWSEndpoint 飞书 WebSocket 长连接建连端点响应。
type FeishuWSEndpoint struct {
	URL          string
	PingInterval time.Duration
}

// SplitMarkdownChunks 将长 Markdown 按段落边界安全分片（按 Unicode 字符数计，对齐 Swift String.count）。
func SplitMarkdownChunks(markdown string, maxLength int) []string {
	trimmed := strings.TrimSpace(markdown)
	if trimmed == "" {
		return nil
	}
	if maxLength <= 0 {
		maxLength = FeishuMaxChunkCharacters
	}
	if utf8.RuneCountInString(trimmed) <= maxLength {
		return []string{trimmed}
	}

	var chunks []string
	var current string
	for _, para := range strings.Split(trimmed, "\n\n") {
		candidate := para
		if current != "" {
			candidate = current + "\n\n" + para
		}
		if utf8.RuneCountInString(candidate) <= maxLength {
			current = candidate
			continue
		}
		if current != "" {
			chunks = append(chunks, current)
			current = ""
		}
		if utf8.RuneCountInString(para) <= maxLength {
			current = para
			continue
		}
		runes := []rune(para)
		for len(runes) > 0 {
			take := min(maxLength, len(runes))
			chunks = append(chunks, string(runes[:take]))
			runes = runes[take:]
		}
	}
	if current != "" {
		chunks = append(chunks, current)
	}
	return chunks
}

// InteractiveMarkdownCardJSON 构造飞书 Schema 2.0 Markdown 交互卡片 JSON 字符串
// （自动将独占一行的 ![alt](img_xxx) 拆分为 Card 2.0 原生 img 元素）。
func InteractiveMarkdownCardJSON(markdown string) (string, error) {
	elements := buildMarkdownCardElements(markdown)
	payload := map[string]any{
		"schema": FeishuCardSchemaVersion,
		"config": map[string]any{
			"wide_screen_mode": true,
		},
		"body": map[string]any{
			"elements": elements,
		},
	}
	data, err := json.Marshal(payload)
	if err != nil {
		return "", err
	}
	return string(data), nil
}

// PlainTextJSON 构造飞书纯文本消息 content JSON 字符串。
func PlainTextJSON(text string) (string, error) {
	data, err := json.Marshal(map[string]string{"text": text})
	if err != nil {
		return "", err
	}
	return string(data), nil
}

func buildMarkdownCardElements(markdown string) []map[string]any {
	lines := strings.Split(markdown, "\n")
	var elements []map[string]any
	var textLines []string
	hasStandaloneImage := false
	var activeFenceChar byte
	activeFenceLen := 0

	flushText := func() {
		segment := strings.TrimSpace(strings.Join(textLines, "\n"))
		textLines = textLines[:0]
		if segment != "" {
			elements = append(elements, map[string]any{
				"tag":     "markdown",
				"content": segment,
			})
		}
	}

	for _, line := range lines {
		if activeFenceChar != 0 {
			textLines = append(textLines, line)
			if isClosingMarkdownFence(line, activeFenceChar, activeFenceLen) {
				activeFenceChar = 0
				activeFenceLen = 0
			}
			continue
		}
		if ch, length, ok := openingMarkdownFence(line); ok {
			activeFenceChar = ch
			activeFenceLen = length
			textLines = append(textLines, line)
			continue
		}
		if sub := standaloneFeishuImageRegex.FindStringSubmatch(line); len(sub) == 3 {
			hasStandaloneImage = true
			flushText()
			elements = append(elements, map[string]any{
				"tag":     "img",
				"img_key": sub[2],
				"alt": map[string]any{
					"tag":     "plain_text",
					"content": sub[1],
				},
				"preview":    true,
				"scale_type": feishuCardImageScaleType,
			})
		} else {
			textLines = append(textLines, line)
		}
	}

	if !hasStandaloneImage {
		return []map[string]any{{"tag": "markdown", "content": markdown}}
	}
	flushText()
	return elements
}

func openingMarkdownFence(line string) (byte, int, bool) {
	trimmed := strings.TrimLeft(line, " \t")
	if len(trimmed) < minFenceChars {
		return 0, 0, false
	}
	ch := trimmed[0]
	if ch != '`' && ch != '~' {
		return 0, 0, false
	}
	runLen := 0
	for runLen < len(trimmed) && trimmed[runLen] == ch {
		runLen++
	}
	if runLen < minFenceChars {
		return 0, 0, false
	}
	rest := trimmed[runLen:]
	if ch == '`' && strings.ContainsRune(rest, '`') {
		return 0, 0, false
	}
	return ch, runLen, true
}

func isClosingMarkdownFence(line string, fenceChar byte, minLen int) bool {
	trimmed := strings.TrimSpace(line)
	if len(trimmed) < minLen {
		return false
	}
	for i := 0; i < len(trimmed); i++ {
		if trimmed[i] != fenceChar {
			return false
		}
	}
	return true
}

// FeishuAPIOption 用于自定义 FeishuAPIClient 的 HTTP 客户端、基础地址、临时目录或时钟。
type FeishuAPIOption func(*FeishuAPIClient)

// WithFeishuHTTPClient 注入自定义 HTTP 客户端。
func WithFeishuHTTPClient(client *http.Client) FeishuAPIOption {
	return func(c *FeishuAPIClient) {
		if client != nil {
			c.client = client
		}
	}
}

// WithFeishuBaseURL 覆盖飞书开放平台基础域名（用于 httptest 模拟测试）。
func WithFeishuBaseURL(baseURL string) FeishuAPIOption {
	return func(c *FeishuAPIClient) {
		if trimmed := strings.TrimRight(strings.TrimSpace(baseURL), "/"); trimmed != "" {
			c.baseURL = trimmed
		}
	}
}

// WithFeishuTempDir 指定下载飞书图片与文件时使用的临时目录。
func WithFeishuTempDir(dir string) FeishuAPIOption {
	return func(c *FeishuAPIClient) {
		if strings.TrimSpace(dir) != "" {
			c.tempDir = dir
		}
	}
}

// WithFeishuClock 注入自定义时钟函数（供测试验证 Token 过期刷新）。
func WithFeishuClock(now func() time.Time) FeishuAPIOption {
	return func(c *FeishuAPIClient) {
		if now != nil {
			c.now = now
		}
	}
}

// FeishuAPIClient 飞书 OpenAPI 客户端：管理 tenant_access_token 缓存、机器人信息、WS 端点、收发回复、卡片、图片上传与媒体下载。
type FeishuAPIClient struct {
	config  protocol.FeishuChannelConfig
	baseURL string
	tempDir string
	client  *http.Client
	now     func() time.Time

	tokenMu        sync.Mutex
	cachedToken    string
	tokenExpiresAt time.Time
}

// NewFeishuAPIClient 构造飞书 OpenAPI 客户端。
func NewFeishuAPIClient(cfg protocol.FeishuChannelConfig, opts ...FeishuAPIOption) *FeishuAPIClient {
	c := &FeishuAPIClient{
		config:  cfg,
		baseURL: FeishuBaseURL(cfg.Domain),
		tempDir: filepath.Join(os.TempDir(), feishuTempSubdir),
		// 不设置全局 Client.Timeout，由各请求按 context.WithTimeout 独立控制（如 UploadImage 60s 不被 30s 截断）。
		client:  &http.Client{},
		now:     time.Now,
	}
	for _, opt := range opts {
		if opt != nil {
			opt(c)
		}
	}
	return c
}

// HTTPClient 返回当前客户端使用的 *http.Client（供 WebSocket 客户端复用测试 Transport）。
func (c *FeishuAPIClient) HTTPClient() *http.Client {
	return c.client
}

// TenantAccessToken 获取或复用有效的 tenant_access_token。
func (c *FeishuAPIClient) TenantAccessToken(ctx context.Context, forceRefresh bool) (string, error) {
	c.tokenMu.Lock()
	defer c.tokenMu.Unlock()

	if !forceRefresh && c.cachedToken != "" && c.now().Before(c.tokenExpiresAt) {
		return c.cachedToken, nil
	}

	reqBody, err := json.Marshal(map[string]string{
		"app_id":     strings.TrimSpace(c.config.AppID),
		"app_secret": strings.TrimSpace(c.config.AppSecret),
	})
	if err != nil {
		return "", err
	}

	data, _, err := c.doRequest(ctx, http.MethodPost, "/open-apis/auth/v3/tenant_access_token/internal", reqBody, map[string]string{
		"Content-Type": "application/json; charset=utf-8",
	}, feishuRequestTimeout)
	if err != nil {
		return "", err
	}

	obj, err := parseFeishuJSON(data)
	if err != nil {
		return "", err
	}
	if err := ensureFeishuSuccess(obj); err != nil {
		return "", err
	}
	token := stringAt(obj, "tenant_access_token")
	if token == "" {
		return "", &APIError{Code: -1, Message: "missing tenant_access_token"}
	}
	expireSec := intAt(obj, "expire", feishuDefaultTokenExpire)
	ttl := time.Duration(expireSec)*time.Second - feishuTokenRefreshLead
	if ttl < feishuTokenMinTTL {
		ttl = feishuTokenMinTTL
	}
	c.cachedToken = token
	c.tokenExpiresAt = c.now().Add(ttl)
	return token, nil
}

// FetchBotInfo 查询当前机器人元信息（用于获取机器人 open_id 识别群聊 @ 与测试连接）。
func (c *FeishuAPIClient) FetchBotInfo(ctx context.Context) (FeishuBotInfo, error) {
	token, err := c.TenantAccessToken(ctx, false)
	if err != nil {
		return FeishuBotInfo{}, err
	}
	data, _, err := c.doRequest(ctx, http.MethodGet, "/open-apis/bot/v3/info", nil, map[string]string{
		"Authorization": "Bearer " + token,
	}, feishuRequestTimeout)
	if err != nil {
		return FeishuBotInfo{}, err
	}
	obj, err := parseFeishuJSON(data)
	if err != nil {
		return FeishuBotInfo{}, err
	}
	if err := ensureFeishuSuccess(obj); err != nil {
		return FeishuBotInfo{}, err
	}
	bot := mapAt(obj, "bot")
	return FeishuBotInfo{
		AppName: stringAt(bot, "app_name"),
		OpenID:  stringAt(bot, "open_id"),
	}, nil
}

// FetchWSEndpoint 获取飞书 WebSocket 长连接动态地址与心跳配置。
func (c *FeishuAPIClient) FetchWSEndpoint(ctx context.Context) (FeishuWSEndpoint, error) {
	reqBody, err := json.Marshal(map[string]string{
		"AppID":     strings.TrimSpace(c.config.AppID),
		"AppSecret": strings.TrimSpace(c.config.AppSecret),
	})
	if err != nil {
		return FeishuWSEndpoint{}, err
	}
	data, _, err := c.doRequest(ctx, http.MethodPost, "/callback/ws/endpoint", reqBody, map[string]string{
		"Content-Type": "application/json; charset=utf-8",
		"locale":       "zh",
	}, feishuRequestTimeout)
	if err != nil {
		return FeishuWSEndpoint{}, err
	}
	obj, err := parseFeishuJSON(data)
	if err != nil {
		return FeishuWSEndpoint{}, err
	}
	if err := ensureFeishuSuccess(obj); err != nil {
		return FeishuWSEndpoint{}, err
	}
	payload := mapAt(obj, "data")
	wsURL := stringAt(payload, "URL")
	if wsURL == "" {
		return FeishuWSEndpoint{}, &APIError{Code: -1, Message: "missing WebSocket URL"}
	}
	if _, err := url.Parse(wsURL); err != nil {
		return FeishuWSEndpoint{}, &APIError{Code: -1, Message: "invalid WebSocket URL"}
	}
	clientCfg := mapAt(payload, "ClientConfig")
	pingSec := intAt(clientCfg, "PingInterval", int(feishuDefaultPingInterval/time.Second))
	pingInterval := time.Duration(pingSec) * time.Second
	if pingInterval < feishuMinPingInterval {
		pingInterval = feishuMinPingInterval
	}
	return FeishuWSEndpoint{
		URL:          wsURL,
		PingInterval: pingInterval,
	}, nil
}

// SendMarkdownReply 向飞书发送 Markdown 回复（自动上传本地图片、优先交互卡片、自动分片、卡片失败降级纯文本）。
func (c *FeishuAPIClient) SendMarkdownReply(ctx context.Context, markdown string, target ReplyTarget) error {
	resolved := ResolveMarkdownImages(ctx, markdown, func(uploadCtx context.Context, localPath string) (string, error) {
		return c.UploadImage(uploadCtx, localPath)
	})
	chunks := SplitMarkdownChunks(resolved, FeishuMaxChunkCharacters)
	if len(chunks) == 0 {
		return nil
	}

	for i, chunk := range chunks {
		useReply := i == 0 && target.ReplyToMessageID != ""
		cardContent, err := InteractiveMarkdownCardJSON(chunk)
		if err != nil {
			return err
		}
		var sendErr error
		if useReply {
			_, sendErr = c.replyMessage(ctx, target.ReplyToMessageID, "interactive", cardContent)
		} else {
			_, sendErr = c.sendMessage(ctx, target.ChatID, "interactive", cardContent)
		}
		if sendErr != nil {
			// 卡片渲染受限或内容不兼容时降级为纯文本，确保回复必达。
			textContent, textErr := PlainTextJSON(chunk)
			if textErr != nil {
				return textErr
			}
			if useReply {
				if _, err := c.replyMessage(ctx, target.ReplyToMessageID, "text", textContent); err != nil {
					return err
				}
			} else {
				if _, err := c.sendMessage(ctx, target.ChatID, "text", textContent); err != nil {
					return err
				}
			}
		}
	}
	return nil
}

// SendInteractiveCard 发送交互卡片（有原消息时引用回复，否则发往对应会话），返回新消息的 message_id。
func (c *FeishuAPIClient) SendInteractiveCard(ctx context.Context, cardJSON string, target ReplyTarget) (string, error) {
	var (
		msgID string
		err   error
	)
	if target.ReplyToMessageID != "" {
		msgID, err = c.replyMessage(ctx, target.ReplyToMessageID, "interactive", cardJSON)
	} else {
		msgID, err = c.sendMessage(ctx, target.ChatID, "interactive", cardJSON)
	}
	if err != nil {
		return "", err
	}
	if msgID == "" {
		return "", &APIError{Code: -1, Message: "missing message_id"}
	}
	return msgID, nil
}

// UpdateInteractiveCard 原地更新已发送的交互卡片内容（PATCH /open-apis/im/v1/messages/:message_id）。
func (c *FeishuAPIClient) UpdateInteractiveCard(ctx context.Context, messageID, cardJSON string) error {
	token, err := c.TenantAccessToken(ctx, false)
	if err != nil {
		return err
	}
	reqBody, err := json.Marshal(map[string]string{"content": cardJSON})
	if err != nil {
		return err
	}
	path := "/open-apis/im/v1/messages/" + url.PathEscape(messageID)
	data, _, err := c.doRequest(ctx, http.MethodPatch, path, reqBody, map[string]string{
		"Authorization": "Bearer " + token,
		"Content-Type":  "application/json; charset=utf-8",
	}, feishuRequestTimeout)
	if err != nil {
		return err
	}
	obj, err := parseFeishuJSON(data)
	if err != nil {
		return err
	}
	return ensureFeishuSuccess(obj)
}

// UploadImage 上传本地图片到飞书消息媒体库（POST /open-apis/im/v1/images），返回 image_key。
func (c *FeishuAPIClient) UploadImage(ctx context.Context, filePath string) (string, error) {
	cleaned := filepath.Clean(filePath)
	info, err := os.Stat(cleaned)
	if err != nil || info.IsDir() {
		return "", fmt.Errorf("%w：image file not found: %s", ErrInvalidConfiguration, cleaned)
	}
	mimeType, ok := FeishuImageMimeType(cleaned)
	if !ok {
		return "", fmt.Errorf("%w：unsupported image format: %s", ErrInvalidConfiguration, filepath.Ext(cleaned))
	}
	fileData, err := os.ReadFile(cleaned)
	if err != nil {
		return "", fmt.Errorf("%w：failed to read image: %v", ErrInvalidConfiguration, err)
	}
	if len(fileData) == 0 {
		return "", fmt.Errorf("%w：image file is empty: %s", ErrInvalidConfiguration, cleaned)
	}
	if len(fileData) > FeishuMaxUploadImageBytes {
		return "", fmt.Errorf("%w：image exceeds 10MB limit: %d bytes", ErrInvalidConfiguration, len(fileData))
	}

	token, err := c.TenantAccessToken(ctx, false)
	if err != nil {
		return "", err
	}
	boundary := "LuluBotBoundary-" + randomHex(12)
	safeName := sanitizedMultipartFileName(filepath.Base(cleaned))
	body := buildImageUploadMultipartBody(boundary, feishuUploadImageTypeMessage, safeName, mimeType, fileData)

	data, _, err := c.doRequest(ctx, http.MethodPost, "/open-apis/im/v1/images", body, map[string]string{
		"Authorization": "Bearer " + token,
		"Content-Type":  "multipart/form-data; boundary=" + boundary,
	}, feishuUploadTimeout)
	if err != nil {
		return "", err
	}
	obj, err := parseFeishuJSON(data)
	if err != nil {
		return "", err
	}
	if err := ensureFeishuSuccess(obj); err != nil {
		return "", err
	}
	payload := mapAt(obj, "data")
	imageKey := stringAt(payload, "image_key")
	if imageKey == "" {
		return "", &APIError{Code: -1, Message: "missing image_key"}
	}
	return imageKey, nil
}

// DownloadImage 下载消息中的图片资源到临时目录，返回本地文件路径。
func (c *FeishuAPIClient) DownloadImage(ctx context.Context, messageID, imageKey string) (string, error) {
	token, err := c.TenantAccessToken(ctx, false)
	if err != nil {
		return "", err
	}
	path := fmt.Sprintf("/open-apis/im/v1/messages/%s/resources/%s?type=image",
		url.PathEscape(messageID), url.PathEscape(imageKey))
	data, resp, err := c.doDownload(ctx, path, token)
	if err != nil {
		return "", err
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return "", &APIError{Code: resp.StatusCode, Message: "failed to download image"}
	}
	ext := detectImageExtension(resp.Header.Get("Content-Type"), data)
	if err := os.MkdirAll(c.tempDir, 0o755); err != nil {
		return "", err
	}
	filePath := filepath.Join(c.tempDir, randomHex(16)+"."+ext)
	if err := os.WriteFile(filePath, data, 0o600); err != nil {
		return "", err
	}
	return filePath, nil
}

// DownloadFile 下载消息中的文件资源到临时目录（保留原文件名并隔离于独立子目录，避免同名覆盖）。
func (c *FeishuAPIClient) DownloadFile(ctx context.Context, messageID, fileKey, fileName string) (string, error) {
	token, err := c.TenantAccessToken(ctx, false)
	if err != nil {
		return "", err
	}
	path := fmt.Sprintf("/open-apis/im/v1/messages/%s/resources/%s?type=file",
		url.PathEscape(messageID), url.PathEscape(fileKey))
	data, resp, err := c.doDownload(ctx, path, token)
	if err != nil {
		return "", err
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return "", &APIError{Code: resp.StatusCode, Message: "failed to download file"}
	}
	safeName := sanitizedFileName(fileName, fileKey)
	dir := filepath.Join(c.tempDir, randomHex(16))
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return "", err
	}
	filePath := filepath.Join(dir, safeName)
	if err := os.WriteFile(filePath, data, 0o600); err != nil {
		return "", err
	}
	return filePath, nil
}

// AddReaction 给指定消息添加表情回复，返回生成的 reaction_id。
func (c *FeishuAPIClient) AddReaction(ctx context.Context, messageID, emojiType string) (string, error) {
	token, err := c.TenantAccessToken(ctx, false)
	if err != nil {
		return "", err
	}
	reqBody, err := json.Marshal(map[string]any{
		"reaction_type": map[string]string{"emoji_type": emojiType},
	})
	if err != nil {
		return "", err
	}
	path := "/open-apis/im/v1/messages/" + url.PathEscape(messageID) + "/reactions"
	data, _, err := c.doRequest(ctx, http.MethodPost, path, reqBody, map[string]string{
		"Authorization": "Bearer " + token,
		"Content-Type":  "application/json; charset=utf-8",
	}, feishuRequestTimeout)
	if err != nil {
		return "", err
	}
	obj, err := parseFeishuJSON(data)
	if err != nil {
		return "", err
	}
	if err := ensureFeishuSuccess(obj); err != nil {
		return "", err
	}
	payload := mapAt(obj, "data")
	reactionID := stringAt(payload, "reaction_id")
	if reactionID == "" {
		return "", &APIError{Code: -1, Message: "missing reaction_id"}
	}
	return reactionID, nil
}

// DeleteReaction 移除指定消息上的表情回复。
func (c *FeishuAPIClient) DeleteReaction(ctx context.Context, messageID, reactionID string) error {
	token, err := c.TenantAccessToken(ctx, false)
	if err != nil {
		return err
	}
	path := fmt.Sprintf("/open-apis/im/v1/messages/%s/reactions/%s",
		url.PathEscape(messageID), url.PathEscape(reactionID))
	data, _, err := c.doRequest(ctx, http.MethodDelete, path, nil, map[string]string{
		"Authorization": "Bearer " + token,
	}, feishuRequestTimeout)
	if err != nil {
		return err
	}
	obj, err := parseFeishuJSON(data)
	if err != nil {
		return err
	}
	return ensureFeishuSuccess(obj)
}

func (c *FeishuAPIClient) replyMessage(ctx context.Context, messageID, msgType, content string) (string, error) {
	token, err := c.TenantAccessToken(ctx, false)
	if err != nil {
		return "", err
	}
	reqBody, err := json.Marshal(map[string]string{
		"msg_type": msgType,
		"content":  content,
	})
	if err != nil {
		return "", err
	}
	path := "/open-apis/im/v1/messages/" + url.PathEscape(messageID) + "/reply"
	data, _, err := c.doRequest(ctx, http.MethodPost, path, reqBody, map[string]string{
		"Authorization": "Bearer " + token,
		"Content-Type":  "application/json; charset=utf-8",
	}, feishuRequestTimeout)
	if err != nil {
		return "", err
	}
	obj, err := parseFeishuJSON(data)
	if err != nil {
		return "", err
	}
	if err := ensureFeishuSuccess(obj); err != nil {
		return "", err
	}
	return stringAt(mapAt(obj, "data"), "message_id"), nil
}

func (c *FeishuAPIClient) sendMessage(ctx context.Context, chatID, msgType, content string) (string, error) {
	token, err := c.TenantAccessToken(ctx, false)
	if err != nil {
		return "", err
	}
	reqBody, err := json.Marshal(map[string]string{
		"receive_id": chatID,
		"msg_type":   msgType,
		"content":    content,
	})
	if err != nil {
		return "", err
	}
	data, _, err := c.doRequest(ctx, http.MethodPost, "/open-apis/im/v1/messages?receive_id_type=chat_id", reqBody, map[string]string{
		"Authorization": "Bearer " + token,
		"Content-Type":  "application/json; charset=utf-8",
	}, feishuRequestTimeout)
	if err != nil {
		return "", err
	}
	obj, err := parseFeishuJSON(data)
	if err != nil {
		return "", err
	}
	if err := ensureFeishuSuccess(obj); err != nil {
		return "", err
	}
	return stringAt(mapAt(obj, "data"), "message_id"), nil
}

func (c *FeishuAPIClient) doRequest(
	ctx context.Context,
	method, path string,
	body []byte,
	headers map[string]string,
	timeout time.Duration,
) ([]byte, *http.Response, error) {
	reqCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()

	var bodyReader io.Reader
	if body != nil {
		bodyReader = bytes.NewReader(body)
	}
	req, err := http.NewRequestWithContext(reqCtx, method, c.baseURL+path, bodyReader)
	if err != nil {
		return nil, nil, fmt.Errorf("%w：%v", ErrInvalidConfiguration, err)
	}
	for k, v := range headers {
		req.Header.Set(k, v)
	}
	resp, err := c.client.Do(req)
	if err != nil {
		return nil, nil, fmt.Errorf("%w：%v", ErrNetwork, err)
	}
	defer func() { _ = resp.Body.Close() }()
	data, err := io.ReadAll(io.LimitReader(resp.Body, feishuMaxAPIResponseBytes))
	if err != nil {
		return nil, resp, fmt.Errorf("%w：%v", ErrNetwork, err)
	}
	return data, resp, nil
}

func (c *FeishuAPIClient) doDownload(ctx context.Context, path, token string) ([]byte, *http.Response, error) {
	reqCtx, cancel := context.WithTimeout(ctx, feishuRequestTimeout)
	defer cancel()

	req, err := http.NewRequestWithContext(reqCtx, http.MethodGet, c.baseURL+path, nil)
	if err != nil {
		return nil, nil, fmt.Errorf("%w：%v", ErrInvalidConfiguration, err)
	}
	req.Header.Set("Authorization", "Bearer "+token)
	resp, err := c.client.Do(req)
	if err != nil {
		return nil, nil, fmt.Errorf("%w：%v", ErrNetwork, err)
	}
	defer func() { _ = resp.Body.Close() }()
	data, err := io.ReadAll(io.LimitReader(resp.Body, feishuMaxMediaDownloadBytes))
	if err != nil {
		return nil, resp, fmt.Errorf("%w：%v", ErrNetwork, err)
	}
	return data, resp, nil
}

func parseFeishuJSON(data []byte) (map[string]any, error) {
	obj, ok := decodeJSONObject(data)
	if !ok {
		return nil, fmt.Errorf("%w：invalid JSON response", ErrNetwork)
	}
	return obj, nil
}

func ensureFeishuSuccess(obj map[string]any) error {
	code := intAt(obj, "code", 0)
	if code != 0 {
		msg := stringAt(obj, "msg")
		if msg == "" {
			msg = "unknown error"
		}
		return &APIError{Code: code, Message: msg}
	}
	return nil
}

func intAt(m map[string]any, key string, fallback int) int {
	if m == nil {
		return fallback
	}
	switch v := m[key].(type) {
	case json.Number:
		if i, err := v.Int64(); err == nil {
			return int(i)
		}
		if f, err := v.Float64(); err == nil {
			return int(f)
		}
	case float64:
		return int(v)
	case int:
		return v
	case int64:
		return int(v)
	}
	return fallback
}

func detectImageExtension(contentType string, data []byte) string {
	lower := strings.ToLower(contentType)
	switch {
	case strings.Contains(lower, "png"):
		return "png"
	case strings.Contains(lower, "jpeg") || strings.Contains(lower, "jpg"):
		return "jpg"
	case strings.Contains(lower, "gif"):
		return "gif"
	case strings.Contains(lower, "webp"):
		return "webp"
	}
	if len(data) >= 4 && data[0] == 0x89 && data[1] == 0x50 && data[2] == 0x4E && data[3] == 0x47 {
		return "png"
	}
	if len(data) >= 3 && data[0] == 0xFF && data[1] == 0xD8 && data[2] == 0xFF {
		return "jpg"
	}
	if len(data) >= 3 && data[0] == 0x47 && data[1] == 0x49 && data[2] == 0x46 {
		return "gif"
	}
	return "png"
}

func buildImageUploadMultipartBody(boundary, imageType, fileName, mimeType string, fileData []byte) []byte {
	var buf bytes.Buffer
	buf.Grow(len(fileData) + 256)
	fmt.Fprintf(&buf, "--%s\r\n", boundary)
	buf.WriteString("Content-Disposition: form-data; name=\"image_type\"\r\n\r\n")
	fmt.Fprintf(&buf, "%s\r\n", imageType)
	fmt.Fprintf(&buf, "--%s\r\n", boundary)
	fmt.Fprintf(&buf, "Content-Disposition: form-data; name=\"image\"; filename=\"%s\"\r\n", fileName)
	fmt.Fprintf(&buf, "Content-Type: %s\r\n\r\n", mimeType)
	buf.Write(fileData)
	fmt.Fprintf(&buf, "\r\n--%s--\r\n", boundary)
	return buf.Bytes()
}

func sanitizedMultipartFileName(raw string) string {
	base := sanitizedFileName(raw, "image.png")
	replacer := strings.NewReplacer("\"", "_", "\r", "_", "\n", "_")
	return replacer.Replace(base)
}

func sanitizedFileName(raw, fallback string) string {
	base := filepath.Base(raw)
	replacer := strings.NewReplacer("/", "_", ":", "_")
	base = strings.TrimSpace(replacer.Replace(base))
	if base == "" || base == "." || base == ".." {
		return fallback
	}
	return base
}

func randomHex(nBytes int) string {
	buf := make([]byte, nBytes)
	_, _ = rand.Read(buf)
	return hex.EncodeToString(buf)
}
