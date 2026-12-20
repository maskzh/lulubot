package engine

import (
	"context"
	"os"
	"strings"

	"github.com/maskzh/lulubot/server/internal/asr"
	"github.com/maskzh/lulubot/server/internal/magpie"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/secrets"
)

// refreshInitialSecretStatus 在后台读取持久化密钥存储并同步语音识别可用状态（不持锁执行外部钥匙串命令，避免阻塞后续 RPC）。
func (e *Engine) refreshInitialSecretStatus() {
	if e.secrets == nil {
		return
	}
	e.spawn(func(_ context.Context) {
		for _, name := range []string{secrets.DeepSeekAPIKey, secrets.MagpieAPIKey} {
			e.secretMu.Lock()
			_, cached := e.secretStatuses[name]
			e.secretMu.Unlock()
			if cached {
				continue
			}
			status := e.secrets.Status(name)
			e.secretMu.Lock()
			if existing, exists := e.secretStatuses[name]; exists {
				status = existing
			} else {
				e.secretStatuses[name] = status
			}
			e.secretMu.Unlock()
		}
		e.updateSpeechRecognitionAvailable()
	})
}

// secretStatus 查询指定密钥的配置状态（优先命中缓存，不持锁执行外部钥匙串命令，绝不返回明文）。
func (e *Engine) secretStatus(name string) protocol.SecretStatus {
	if e.secrets == nil {
		return protocol.SecretStatus{IsConfigured: false}
	}
	e.secretMu.Lock()
	if cached, ok := e.secretStatuses[name]; ok {
		e.secretMu.Unlock()
		return cached
	}
	e.secretMu.Unlock()

	status := e.secrets.Status(name)
	e.secretMu.Lock()
	if cached, ok := e.secretStatuses[name]; ok {
		e.secretMu.Unlock()
		return cached
	}
	e.secretStatuses[name] = status
	e.secretMu.Unlock()
	return status
}

// setSecret 写入或清除指定密钥，刷新缓存并在语音转文字相关密钥变化时广播 speechRecognitionAvailable。
func (e *Engine) setSecret(name string, value *string) (protocol.SecretStatus, error) {
	if e.secrets == nil {
		return protocol.SecretStatus{}, secrets.ErrStorageUnavailable
	}
	if err := e.secrets.Set(name, value); err != nil {
		return protocol.SecretStatus{}, err
	}
	status := e.secrets.Status(name)
	e.secretMu.Lock()
	e.secretStatuses[name] = status
	e.secretMu.Unlock()

	if name == secrets.DeepSeekAPIKey || name == secrets.MagpieAPIKey {
		e.updateSpeechRecognitionAvailable()
	}
	return status, nil
}

// updateSpeechRecognitionAvailable 在单写者循环内按最新提供商配置与密钥缓存重新计算并广播语音识别可用性。
func (e *Engine) updateSpeechRecognitionAvailable() {
	e.doSync(func() {
		e.applySpeechSettingsLocked(true)
	})
}

// applySpeechSettingsLocked 在持有单写者锁时同步语音转文字提供商配置与可用状态。
func (e *Engine) applySpeechSettingsLocked(broadcast bool) {
	if e.transcriber != nil {
		e.transcriber.SetConfig(e.speechConfigLocked())
	}
	available := e.speechRecognitionReadyLocked()
	if e.speechRecognitionAvailable == available {
		return
	}
	e.speechRecognitionAvailable = available
	if broadcast {
		e.broadcastLocked(
			protocol.EventSpeechRecognitionAvailable,
			protocol.SpeechRecognitionAvailableEventData{
				SpeechRecognitionAvailable: e.speechRecognitionAvailable,
			},
		)
	}
}

// speechConfigLocked 读取服务端设置中的语音转文字提供商配置（调用方持有单写者锁）。
func (e *Engine) speechConfigLocked() asr.Config {
	cfg := asr.Config{Provider: asr.Provider(e.serverSettings.SpeechToTextProvider)}
	switch cfg.Provider {
	case asr.ProviderMagpie:
		cfg.BaseURL = magpie.APIBaseURL(e.serverSettings.MagpieBaseURL)
	case asr.ProviderDeepSeek, "":
		cfg.BaseURL = strings.TrimSpace(e.serverSettings.DeepSeekBaseURL)
	}
	return cfg
}

// secretConfiguredLocked 读取密钥缓存中的配置状态，未加载时退回环境变量判断（调用方持有单写者锁）。
func (e *Engine) secretConfiguredLocked(name string) bool {
	e.secretMu.Lock()
	status, cached := e.secretStatuses[name]
	e.secretMu.Unlock()
	if !cached {
		return strings.TrimSpace(os.Getenv(name)) != ""
	}
	return status.IsConfigured
}

// speechRecognitionReadyLocked 判断当前语音转文字配置是否可用：DeepSeek 看 API Key，Magpie 有默认地址即可用（调用方持有单写者锁）。
func (e *Engine) speechRecognitionReadyLocked() bool {
	provider := asr.Provider(strings.TrimSpace(string(e.speechConfigLocked().Provider)))
	if provider == "" {
		provider = asr.ProviderDeepSeek
	}
	switch provider {
	case asr.ProviderDeepSeek:
		return e.serverSettings.DeepSeekEnabled && e.secretConfiguredLocked(secrets.DeepSeekAPIKey)
	case asr.ProviderMagpie:
		return e.serverSettings.MagpieEnabled
	default:
		return false
	}
}

// transcribeAudio 调用语音识别器将 16-bit PCM WAV 音频转为文本。
func (e *Engine) transcribeAudio(ctx context.Context, wav []byte) (string, error) {
	if e.transcriber == nil {
		return "", asr.ErrNotConfigured
	}
	return e.transcriber.Transcribe(ctx, wav)
}
