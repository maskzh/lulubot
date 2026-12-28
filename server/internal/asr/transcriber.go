package asr

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"mime/multipart"
	"net/http"
	"net/textproto"
	"strings"
	"sync"
	"time"

	"github.com/maskzh/lulubot/server/internal/secrets"
)

// 语音识别请求及重试参数常量。
const (
	// MaxBytes 接口允许上传的最大音频体积（8 MiB）。
	MaxBytes = 8 << 20
	// MaxDuration 接口允许的最长音频时长（秒）。
	MaxDuration = 120.0
	// MaxRetries 可重试状态码的最大重试次数（不含首次请求）。
	MaxRetries = 2
	// RetryBaseDelay 指数退避的首次重试等待时间，之后每次翻倍（0.5s、1s）。
	RetryBaseDelay = 500 * time.Millisecond
	// DefaultTimeout 单次 HTTP 请求默认超时时间。
	DefaultTimeout = 60 * time.Second
	// UploadFieldName multipart 上传音频使用的表单字段名。
	UploadFieldName = "file"
	// UploadFileName multipart 上传 WAV 音频使用的文件名。
	UploadFileName = "a.wav"
	// UploadOggFileName multipart 上传 Ogg Opus 音频使用的文件名。
	UploadOggFileName = "a.ogg"
	// UploadWAVContentType WAV 音频上传的 Content-Type。
	UploadWAVContentType = "audio/wav"
	// UploadOggContentType Ogg Opus 音频上传的 Content-Type。
	UploadOggContentType = "audio/ogg"
	// MaxErrorMessageRunes 错误文案中保留的服务端原话最大字符数。
	MaxErrorMessageRunes = 200
	// maxResponseBytes 读取服务端响应体的保护上限（4 MiB）。
	maxResponseBytes = 4 << 20
)

// 语音识别失败哨兵错误（文案可直接提示客户端，绝不包含密钥）。
var (
	// ErrNotConfigured 语音转文字提供商未配置完整。
	ErrNotConfigured = errors.New("未配置语音转文字服务")
	// ErrUnsupportedAudio 音频格式不是合法的 16-bit PCM WAV 或 Ogg Opus。
	ErrUnsupportedAudio = errors.New("语音识别只支持 16-bit PCM WAV 或 Ogg Opus")
	// ErrTooLarge 音频体积超过 8 MiB 上限。
	ErrTooLarge = errors.New("录音太大，无法识别")
	// ErrTooLong 音频时长超过 120 秒上限。
	ErrTooLong = errors.New("录音太长，无法识别")
	// ErrBadResponse 服务端成功应答但 JSON 结构不合法。
	ErrBadResponse = errors.New("语音识别服务应答格式不对")
)

// HTTPError 表示语音识别接口返回了非 2xx 状态码。
type HTTPError struct {
	Status  int
	Message string
}

// Error 返回面向用户的中文失败原因（不包含任何密钥）。
func (e *HTTPError) Error() string {
	return fmt.Sprintf("语音识别失败（%d）：%s", e.Status, e.Message)
}

// Option 用于自定义 Transcriber 的 HTTP 客户端、接口地址或休眠函数（便于测试注入）。
type Option func(*Transcriber)

// WithHTTPClient 注入自定义 HTTP 客户端。
func WithHTTPClient(client *http.Client) Option {
	return func(t *Transcriber) {
		if client != nil {
			t.client = client
		}
	}
}

// WithEndpoint 注入默认接口地址（提供商配置未填写接口地址时使用，便于测试注入）。
func WithEndpoint(endpoint string) Option {
	return func(t *Transcriber) {
		if strings.TrimSpace(endpoint) != "" {
			t.endpointOverride = strings.TrimSpace(endpoint)
		}
	}
}

// WithConfig 注入初始的语音转文字提供商配置。
func WithConfig(cfg Config) Option {
	return func(t *Transcriber) {
		t.config = cfg
	}
}

// WithSleep 注入自定义退避等待函数（供单元测试验证退避间隔而不真实阻塞）。
func WithSleep(fn func(context.Context, time.Duration) error) Option {
	return func(t *Transcriber) {
		if fn != nil {
			t.sleep = fn
		}
	}
}

// Transcriber 语音转文字执行器：按当前提供商配置把音频（WAV / Ogg Opus）发往对应 ASR 接口，密钥实时从 Secrets 读取且不进日志或错误文案。
type Transcriber struct {
	secrets          *secrets.Secrets
	client           *http.Client
	sleep            func(context.Context, time.Duration) error
	mu               sync.RWMutex
	config           Config
	endpointOverride string
}

// NewTranscriber 构造语音转文字执行器（默认 DeepSeek 提供商）。
func NewTranscriber(sec *secrets.Secrets, opts ...Option) *Transcriber {
	t := &Transcriber{
		secrets: sec,
		client:  &http.Client{Timeout: DefaultTimeout},
		sleep:   defaultSleep,
	}
	for _, opt := range opts {
		if opt != nil {
			opt(t)
		}
	}
	return t
}

// SetConfig 更新语音转文字提供商配置（并发安全）。
func (t *Transcriber) SetConfig(cfg Config) {
	t.mu.Lock()
	t.config = cfg
	t.mu.Unlock()
}

// RetryDelay 返回第 attempt 次重试（从 0 开始）前的等待时长：0.5s、1s……
func RetryDelay(attempt int) time.Duration {
	if attempt < 0 {
		attempt = 0
	}
	return RetryBaseDelay * (1 << attempt)
}

// Transcribe 按魔数嗅探 WAV / Ogg Opus 并上传至当前提供商，返回裁剪空白后的识别文本。
func (t *Transcriber) Transcribe(ctx context.Context, audio []byte) (string, error) {
	if t == nil {
		return "", ErrNotConfigured
	}
	resolved, err := t.resolve()
	if err != nil {
		return "", err
	}
	apiKey := resolved.apiKey

	duration, fileName, partType, err := parseAudioInfo(audio)
	if err != nil {
		return "", err
	}
	if len(audio) > MaxBytes {
		return "", ErrTooLarge
	}
	if duration > MaxDuration {
		return "", ErrTooLong
	}

	body, contentType, err := buildMultipartBody(audio, fileName, partType)
	if err != nil {
		return "", errors.New(redactSecret("构造语音识别请求失败："+err.Error(), apiKey))
	}

	for attempt := 0; ; attempt++ {
		req, err := http.NewRequestWithContext(ctx, http.MethodPost, resolved.endpoint, bytes.NewReader(body))
		if err != nil {
			return "", errors.New(redactSecret("构造语音识别请求失败："+err.Error(), apiKey))
		}
		if apiKey != "" {
			req.Header.Set("Authorization", "Bearer "+apiKey)
		}
		req.Header.Set("Content-Type", contentType)

		resp, err := t.client.Do(req)
		if err != nil {
			return "", errors.New(redactSecret("语音识别请求失败："+err.Error(), apiKey))
		}
		respBody, readErr := io.ReadAll(io.LimitReader(resp.Body, maxResponseBytes))
		_ = resp.Body.Close()
		if readErr != nil {
			return "", errors.New(redactSecret("读取语音识别应答失败："+readErr.Error(), apiKey))
		}

		if resp.StatusCode >= 200 && resp.StatusCode < 300 {
			text, ok := parseASRText(respBody)
			if !ok {
				return "", ErrBadResponse
			}
			return text, nil
		}

		if isRetryableStatus(resp.StatusCode) && attempt < MaxRetries {
			if err := t.sleep(ctx, RetryDelay(attempt)); err != nil {
				return "", err
			}
			continue
		}

		msg := redactSecret(extractErrorMessage(respBody), apiKey)
		return "", &HTTPError{Status: resp.StatusCode, Message: msg}
	}
}

func isRetryableStatus(status int) bool {
	return status == http.StatusTooManyRequests ||
		status == http.StatusServiceUnavailable ||
		status == http.StatusGatewayTimeout
}

func defaultSleep(ctx context.Context, d time.Duration) error {
	timer := time.NewTimer(d)
	defer timer.Stop()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-timer.C:
		return nil
	}
}

// parseAudioInfo 按文件魔数嗅探格式并返回时长与 multipart 元信息。
func parseAudioInfo(audio []byte) (duration float64, fileName, partType string, err error) {
	switch {
	case len(audio) >= 4 && string(audio[0:4]) == "RIFF":
		info, parseErr := ParseWAVInfo(audio)
		if parseErr != nil {
			return 0, "", "", ErrUnsupportedAudio
		}
		return info.Duration(), UploadFileName, UploadWAVContentType, nil
	case len(audio) >= 4 && string(audio[0:4]) == "OggS":
		info, parseErr := ParseOggOpusInfo(audio)
		if parseErr != nil {
			return 0, "", "", ErrUnsupportedAudio
		}
		return info.Duration(), UploadOggFileName, UploadOggContentType, nil
	default:
		return 0, "", "", ErrUnsupportedAudio
	}
}

func buildMultipartBody(audio []byte, fileName, partType string) ([]byte, string, error) {
	var buf bytes.Buffer
	buf.Grow(len(audio) + 256)
	writer := multipart.NewWriter(&buf)
	hdr := make(textproto.MIMEHeader)
	hdr.Set("Content-Disposition", fmt.Sprintf("form-data; name=%q; filename=%q", UploadFieldName, fileName))
	hdr.Set("Content-Type", partType)
	part, err := writer.CreatePart(hdr)
	if err != nil {
		return nil, "", err
	}
	if _, err := part.Write(audio); err != nil {
		return nil, "", err
	}
	if err := writer.Close(); err != nil {
		return nil, "", err
	}
	return buf.Bytes(), writer.FormDataContentType(), nil
}

func parseASRText(body []byte) (string, bool) {
	var resp struct {
		Text *string `json:"text"`
	}
	if err := json.Unmarshal(body, &resp); err != nil || resp.Text == nil {
		return "", false
	}
	return strings.TrimSpace(*resp.Text), true
}

func extractErrorMessage(body []byte) string {
	var obj map[string]any
	var msg string
	if err := json.Unmarshal(body, &obj); err == nil {
		if errObj, ok := obj["error"].(map[string]any); ok {
			if s, ok := errObj["message"].(string); ok {
				msg = s
			}
		}
		if msg == "" {
			if s, ok := obj["message"].(string); ok {
				msg = s
			}
		}
	}
	if msg == "" {
		msg = string(body)
	}
	trimmed := strings.TrimSpace(msg)
	runes := []rune(trimmed)
	if len(runes) > MaxErrorMessageRunes {
		return string(runes[:MaxErrorMessageRunes])
	}
	return trimmed
}

// redactSecret 清除错误文本中可能被服务端回显或 URL 附带的 API Key 明文。
func redactSecret(text, secret string) string {
	if secret == "" {
		return text
	}
	return strings.ReplaceAll(text, secret, "***")
}
