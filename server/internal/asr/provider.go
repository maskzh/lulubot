package asr

import (
	"errors"
	"fmt"
	"strings"

	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/secrets"
)

// Provider 语音转文字提供商标识（线协议值见 protocol.SpeechProvider*）。
type Provider string

// 支持的语音转文字提供商。
const (
	// ProviderDeepSeek DeepSeek 语音识别。
	ProviderDeepSeek Provider = protocol.SpeechProviderDeepSeek
	// ProviderMagpie Magpie 网关语音转文字接口。
	ProviderMagpie Provider = protocol.SpeechProviderMagpie
)

// 提供商默认地址与转写路径常量。
const (
	// DefaultDeepSeekBaseURL DeepSeek 默认 Base URL。
	DefaultDeepSeekBaseURL = "https://api.deepseek.com/v1"
	// DefaultMagpieBaseURL Magpie 默认 Base URL。
	DefaultMagpieBaseURL = "http://127.0.0.1:3425/v1"
	// DeepSeekTranscriptionsPath DeepSeek 语音识别路径。
	DeepSeekTranscriptionsPath = "/tools/asr"
	// MagpieTranscriptionsPath Magpie 语音转写路径。
	MagpieTranscriptionsPath = "/audio/transcriptions"
)

// ErrUnsupportedProvider 不支持的语音转文字提供商。
var ErrUnsupportedProvider = errors.New("不支持的语音转文字提供商")

// Config 语音转文字提供商的非敏感配置（随 ServerSettings 持久化）。
type Config struct {
	// Provider 提供商标识；空值按 DeepSeek 处理。
	Provider Provider
	// BaseURL Base URL 覆盖；留空使用该提供商的默认地址。
	BaseURL string
}

// providerSpec 单个提供商的固定参数。
type providerSpec struct {
	// defaultBaseURL 默认 Base URL。
	defaultBaseURL string
	// transcriptionsPath 语音转写路径（拼在 Base URL 后）。
	transcriptionsPath string
	// secretName API Key 密钥名。
	secretName string
	// requireKey 是否必须配置 API Key。
	requireKey bool
}

// providers 已支持的语音转文字提供商表。
var providers = map[Provider]providerSpec{
	ProviderDeepSeek: {
		defaultBaseURL:     DefaultDeepSeekBaseURL,
		transcriptionsPath: DeepSeekTranscriptionsPath,
		secretName:         secrets.DeepSeekAPIKey,
		requireKey:         true,
	},
	ProviderMagpie: {
		defaultBaseURL:     DefaultMagpieBaseURL,
		transcriptionsPath: MagpieTranscriptionsPath,
		secretName:         secrets.MagpieAPIKey,
	},
}

// normalize 补齐默认提供商并裁剪配置空白。
func (c Config) normalize() Config {
	c.Provider = Provider(strings.TrimSpace(string(c.Provider)))
	if c.Provider == "" {
		c.Provider = ProviderDeepSeek
	}
	c.BaseURL = strings.TrimSpace(c.BaseURL)
	return c
}

// resolvedRequest 单次转写请求解析后的实际参数。
type resolvedRequest struct {
	// endpoint 实际请求的接口地址。
	endpoint string
	// apiKey Authorization Bearer 令牌（空串表示不鉴权）。
	apiKey string
}

// resolve 根据当前提供商配置与密钥解析单次请求参数。
func (t *Transcriber) resolve() (resolvedRequest, error) {
	t.mu.RLock()
	cfg := t.config.normalize()
	override := strings.TrimSpace(t.endpointOverride)
	t.mu.RUnlock()

	spec, ok := providers[cfg.Provider]
	if !ok {
		return resolvedRequest{}, fmt.Errorf("%w：%s", ErrUnsupportedProvider, cfg.Provider)
	}

	apiKey := ""
	if t.secrets != nil {
		apiKey, _ = t.secrets.Value(spec.secretName)
	}
	if spec.requireKey && apiKey == "" {
		return resolvedRequest{}, fmt.Errorf("%w：请在 设置 → 集成 中配置 API Key", ErrNotConfigured)
	}

	endpoint := override
	if cfg.BaseURL != "" {
		endpoint = transcribeEndpoint(cfg.BaseURL, spec.transcriptionsPath)
	} else if endpoint == "" {
		endpoint = transcribeEndpoint(spec.defaultBaseURL, spec.transcriptionsPath)
	}
	return resolvedRequest{endpoint: endpoint, apiKey: apiKey}, nil
}

// transcribeEndpoint 由 Base URL 得到转写接口地址：已带该路径时原样使用，否则拼接该路径。
func transcribeEndpoint(baseURL, path string) string {
	trimmed := strings.TrimRight(baseURL, "/")
	if strings.HasSuffix(trimmed, path) {
		return trimmed
	}
	return trimmed + path
}
