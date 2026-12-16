package im

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"
	"unicode/utf8"

	lark "github.com/larksuite/oapi-sdk-go/v3"
	larkcore "github.com/larksuite/oapi-sdk-go/v3/core"
	larkim "github.com/larksuite/oapi-sdk-go/v3/service/im/v1"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/util"
)

// 飞书 OpenAPI 客户端与 Markdown 卡片格式化常量。
const (
	// FeishuMaxChunkCharacters 飞书交互卡片单条消息安全字符上限（官方约 30KB，预留 JSON 包装余量）。
	FeishuMaxChunkCharacters = 8_000
	// feishuCardImageScaleType 飞书 2.0 卡片图片缩放模式（水平铺满容器宽度）。
	feishuCardImageScaleType = "fit_horizontal"
	// feishuRequestTimeout 普通 OpenAPI 请求默认超时时间。
	feishuRequestTimeout = 30 * time.Second
	// feishuUploadTimeout 图片上传请求超时时间。
	feishuUploadTimeout = 60 * time.Second
	// feishuUploadImageTypeMessage 飞书消息图片上传类型字段值。
	feishuUploadImageTypeMessage = "message"
	// feishuMaxMediaDownloadBytes 媒体文件下载读取保护上限（64 MiB）。
	feishuMaxMediaDownloadBytes = 64 << 20
	// feishuTempSubdir 下载飞书附件使用的默认临时子目录名。
	feishuTempSubdir = "lulubot-im-feishu"
	// feishuReceiveIDTypeChatID 按会话 ID 发送消息的 receive_id_type 取值。
	feishuReceiveIDTypeChatID = "chat_id"
	// feishuResourceTypeImage 下载消息图片资源的 type 参数值。
	feishuResourceTypeImage = "image"
	// feishuResourceTypeFile 下载消息文件资源的 type 参数值。
	feishuResourceTypeFile = "file"
)

// standaloneFeishuImageRegex 匹配独占一行的飞书图片 Markdown：![alt](img_xxx)。
var standaloneFeishuImageRegex = regexp.MustCompile(`^\s*!\[([^\]]*)\]\((img_[^\s)]+)\)\s*$`)

// FeishuBotInfo 飞书机器人自身元信息（GET /open-apis/bot/v3/info）。
type FeishuBotInfo struct {
	AppName string
	OpenID  string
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

// FeishuAPIOption 用于自定义 FeishuAPIClient 的 HTTP 客户端、基础地址或临时目录。
type FeishuAPIOption func(*FeishuAPIClient)

// WithFeishuHTTPClient 注入自定义 HTTP 客户端。
func WithFeishuHTTPClient(client *http.Client) FeishuAPIOption {
	return func(c *FeishuAPIClient) {
		if client != nil {
			c.httpClient = client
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

// FeishuAPIClient 基于官方 larksuite/oapi-sdk-go/v3 的飞书 OpenAPI 客户端：
// 自动管理 tenant_access_token 缓存与刷新，封装机器人信息、收发回复、卡片更新、图片上传、媒体下载与表情回复。
type FeishuAPIClient struct {
	config     protocol.FeishuChannelConfig
	baseURL    string
	tempDir    string
	httpClient *http.Client
	sdk        *lark.Client
}

// NewFeishuAPIClient 构造飞书 OpenAPI 客户端。
func NewFeishuAPIClient(cfg protocol.FeishuChannelConfig, opts ...FeishuAPIOption) *FeishuAPIClient {
	c := &FeishuAPIClient{
		config:  cfg,
		baseURL: FeishuBaseURL(cfg.Domain),
		tempDir: filepath.Join(os.TempDir(), feishuTempSubdir),
		// 不设置全局 Client.Timeout，由各请求按 context.WithTimeout 独立控制（如 UploadImage 60s 不被 30s 截断）。
		httpClient: &http.Client{},
	}
	for _, opt := range opts {
		if opt != nil {
			opt(c)
		}
	}
	c.sdk = lark.NewClient(
		strings.TrimSpace(c.config.AppID),
		strings.TrimSpace(c.config.AppSecret),
		lark.WithOpenBaseUrl(c.baseURL),
		lark.WithHttpClient(c.httpClient),
		lark.WithEnableTokenCache(true),
		lark.WithLogLevel(larkcore.LogLevelError),
	)
	return c
}

// BaseURL 返回当前客户端生效的飞书开放平台基础地址。
func (c *FeishuAPIClient) BaseURL() string {
	return c.baseURL
}

// HTTPClient 返回当前客户端使用的 *http.Client（供 WebSocket 客户端复用测试 Transport）。
func (c *FeishuAPIClient) HTTPClient() *http.Client {
	return c.httpClient
}

// FetchBotInfo 查询当前机器人元信息（GET /open-apis/bot/v3/info，用于获取机器人 open_id 与测试连接）。
func (c *FeishuAPIClient) FetchBotInfo(ctx context.Context) (FeishuBotInfo, error) {
	reqCtx, cancel := context.WithTimeout(ctx, feishuRequestTimeout)
	defer cancel()

	resp, err := c.sdk.Get(reqCtx, "/open-apis/bot/v3/info", nil, larkcore.AccessTokenTypeTenant)
	if err != nil {
		return FeishuBotInfo{}, fmt.Errorf("%w：%v", ErrNetwork, err)
	}
	if resp == nil {
		return FeishuBotInfo{}, fmt.Errorf("%w：empty response", ErrNetwork)
	}
	obj, ok := decodeJSONObject(resp.RawBody)
	if !ok {
		return FeishuBotInfo{}, fmt.Errorf("%w：invalid JSON response", ErrNetwork)
	}
	if code := intFromAny(obj["code"]); code != 0 {
		msg := stringAt(obj, "msg")
		if msg == "" {
			msg = "unknown error"
		}
		return FeishuBotInfo{}, &APIError{Code: code, Message: msg}
	}
	bot := mapAt(obj, "bot")
	return FeishuBotInfo{
		AppName: stringAt(bot, "app_name"),
		OpenID:  stringAt(bot, "open_id"),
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
	reqCtx, cancel := context.WithTimeout(ctx, feishuRequestTimeout)
	defer cancel()

	req := larkim.NewPatchMessageReqBuilder().
		MessageId(messageID).
		Body(larkim.NewPatchMessageReqBodyBuilder().Content(cardJSON).Build()).
		Build()
	resp, err := c.sdk.Im.V1.Message.Patch(reqCtx, req)
	if err != nil {
		return fmt.Errorf("%w：%v", ErrNetwork, err)
	}
	if !resp.Success() {
		return apiErrorFromSDK(resp.CodeError)
	}
	return nil
}

// UploadImage 通过官方 SDK 上传本地图片到飞书消息媒体库（POST /open-apis/im/v1/images），返回 image_key。
func (c *FeishuAPIClient) UploadImage(ctx context.Context, filePath string) (string, error) {
	cleaned := filepath.Clean(filePath)
	info, err := os.Stat(cleaned)
	if err != nil || info.IsDir() {
		return "", fmt.Errorf("%w：image file not found: %s", ErrInvalidConfiguration, cleaned)
	}
	if _, ok := FeishuImageMimeType(cleaned); !ok {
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

	reqCtx, cancel := context.WithTimeout(ctx, feishuUploadTimeout)
	defer cancel()

	req := larkim.NewCreateImageReqBuilder().
		Body(larkim.NewCreateImageReqBodyBuilder().
			ImageType(feishuUploadImageTypeMessage).
			Image(bytes.NewReader(fileData)).
			Build()).
		Build()
	resp, err := c.sdk.Im.V1.Image.Create(reqCtx, req)
	if err != nil {
		return "", fmt.Errorf("%w：%v", ErrNetwork, err)
	}
	if !resp.Success() {
		return "", apiErrorFromSDK(resp.CodeError)
	}
	if resp.Data == nil || resp.Data.ImageKey == nil || *resp.Data.ImageKey == "" {
		return "", &APIError{Code: -1, Message: "missing image_key"}
	}
	return *resp.Data.ImageKey, nil
}

// DownloadImage 通过官方 SDK 下载消息中的图片资源到临时目录，返回本地文件路径。
func (c *FeishuAPIClient) DownloadImage(ctx context.Context, messageID, imageKey string) (string, error) {
	data, contentType, err := c.downloadResource(ctx, messageID, imageKey, feishuResourceTypeImage)
	if err != nil {
		return "", err
	}
	ext := detectImageExtension(contentType, data)
	if err := os.MkdirAll(c.tempDir, 0o755); err != nil {
		return "", err
	}
	filePath := filepath.Join(c.tempDir, util.RandomHex(16)+"."+ext)
	if err := os.WriteFile(filePath, data, 0o600); err != nil {
		return "", err
	}
	return filePath, nil
}

// DownloadFile 通过官方 SDK 下载消息中的文件资源到临时目录（保留原文件名并隔离于独立子目录，避免同名覆盖）。
func (c *FeishuAPIClient) DownloadFile(ctx context.Context, messageID, fileKey, fileName string) (string, error) {
	data, _, err := c.downloadResource(ctx, messageID, fileKey, feishuResourceTypeFile)
	if err != nil {
		return "", err
	}
	safeName := sanitizedFileName(fileName, fileKey)
	dir := filepath.Join(c.tempDir, util.RandomHex(16))
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return "", err
	}
	filePath := filepath.Join(dir, safeName)
	if err := os.WriteFile(filePath, data, 0o600); err != nil {
		return "", err
	}
	return filePath, nil
}

func (c *FeishuAPIClient) downloadResource(ctx context.Context, messageID, fileKey, resourceType string) ([]byte, string, error) {
	reqCtx, cancel := context.WithTimeout(ctx, feishuRequestTimeout)
	defer cancel()

	req := larkim.NewGetMessageResourceReqBuilder().
		MessageId(messageID).
		FileKey(fileKey).
		Type(resourceType).
		Build()
	resp, err := c.sdk.Im.V1.MessageResource.Get(reqCtx, req)
	if err != nil {
		return nil, "", fmt.Errorf("%w：%v", ErrNetwork, err)
	}
	if !resp.Success() {
		return nil, "", apiErrorFromSDK(resp.CodeError)
	}
	if resp.ApiResp != nil && (resp.StatusCode < 200 || resp.StatusCode >= 300) {
		return nil, "", &APIError{Code: resp.StatusCode, Message: "failed to download resource"}
	}
	var data []byte
	if resp.File != nil {
		data, err = io.ReadAll(io.LimitReader(resp.File, feishuMaxMediaDownloadBytes))
		if err != nil {
			return nil, "", fmt.Errorf("%w：%v", ErrNetwork, err)
		}
	} else if resp.ApiResp != nil {
		data = resp.RawBody
	}
	contentType := ""
	if resp.ApiResp != nil {
		contentType = resp.Header.Get("Content-Type")
	}
	return data, contentType, nil
}

// AddReaction 给指定消息添加表情回复，返回生成的 reaction_id。
func (c *FeishuAPIClient) AddReaction(ctx context.Context, messageID, emojiType string) (string, error) {
	reqCtx, cancel := context.WithTimeout(ctx, feishuRequestTimeout)
	defer cancel()

	req := larkim.NewCreateMessageReactionReqBuilder().
		MessageId(messageID).
		Body(larkim.NewCreateMessageReactionReqBodyBuilder().
			ReactionType(larkim.NewEmojiBuilder().EmojiType(emojiType).Build()).
			Build()).
		Build()
	resp, err := c.sdk.Im.V1.MessageReaction.Create(reqCtx, req)
	if err != nil {
		return "", fmt.Errorf("%w：%v", ErrNetwork, err)
	}
	if !resp.Success() {
		return "", apiErrorFromSDK(resp.CodeError)
	}
	if resp.Data == nil || resp.Data.ReactionId == nil || *resp.Data.ReactionId == "" {
		return "", &APIError{Code: -1, Message: "missing reaction_id"}
	}
	return *resp.Data.ReactionId, nil
}

// DeleteReaction 移除指定消息上的表情回复。
func (c *FeishuAPIClient) DeleteReaction(ctx context.Context, messageID, reactionID string) error {
	reqCtx, cancel := context.WithTimeout(ctx, feishuRequestTimeout)
	defer cancel()

	req := larkim.NewDeleteMessageReactionReqBuilder().
		MessageId(messageID).
		ReactionId(reactionID).
		Build()
	resp, err := c.sdk.Im.V1.MessageReaction.Delete(reqCtx, req)
	if err != nil {
		return fmt.Errorf("%w：%v", ErrNetwork, err)
	}
	if !resp.Success() {
		return apiErrorFromSDK(resp.CodeError)
	}
	return nil
}

func (c *FeishuAPIClient) replyMessage(ctx context.Context, messageID, msgType, content string) (string, error) {
	reqCtx, cancel := context.WithTimeout(ctx, feishuRequestTimeout)
	defer cancel()

	req := larkim.NewReplyMessageReqBuilder().
		MessageId(messageID).
		Body(larkim.NewReplyMessageReqBodyBuilder().
			MsgType(msgType).
			Content(content).
			Build()).
		Build()
	resp, err := c.sdk.Im.V1.Message.Reply(reqCtx, req)
	if err != nil {
		return "", fmt.Errorf("%w：%v", ErrNetwork, err)
	}
	if !resp.Success() {
		return "", apiErrorFromSDK(resp.CodeError)
	}
	if resp.Data != nil && resp.Data.MessageId != nil {
		return *resp.Data.MessageId, nil
	}
	return "", nil
}

func (c *FeishuAPIClient) sendMessage(ctx context.Context, chatID, msgType, content string) (string, error) {
	reqCtx, cancel := context.WithTimeout(ctx, feishuRequestTimeout)
	defer cancel()

	req := larkim.NewCreateMessageReqBuilder().
		ReceiveIdType(feishuReceiveIDTypeChatID).
		Body(larkim.NewCreateMessageReqBodyBuilder().
			ReceiveId(chatID).
			MsgType(msgType).
			Content(content).
			Build()).
		Build()
	resp, err := c.sdk.Im.V1.Message.Create(reqCtx, req)
	if err != nil {
		return "", fmt.Errorf("%w：%v", ErrNetwork, err)
	}
	if !resp.Success() {
		return "", apiErrorFromSDK(resp.CodeError)
	}
	if resp.Data != nil && resp.Data.MessageId != nil {
		return *resp.Data.MessageId, nil
	}
	return "", nil
}

func apiErrorFromSDK(ce larkcore.CodeError) error {
	msg := strings.TrimSpace(ce.Msg)
	if msg == "" {
		msg = "unknown error"
	}
	return &APIError{Code: ce.Code, Message: msg}
}

func intFromAny(raw any) int {
	switch v := raw.(type) {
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
	return 0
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

func sanitizedFileName(raw, fallback string) string {
	base := filepath.Base(raw)
	replacer := strings.NewReplacer("/", "_", ":", "_")
	base = strings.TrimSpace(replacer.Replace(base))
	if base == "" || base == "." || base == ".." {
		return fallback
	}
	return base
}
