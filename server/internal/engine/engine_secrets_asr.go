package engine

import (
	"context"

	"github.com/maskzh/lulubot/server/internal/asr"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/secrets"
)

// refreshInitialSecretStatus 在后台读取持久化密钥存储并同步语音识别可用状态（不持锁执行外部钥匙串命令，避免阻塞后续 RPC）。
func (e *Engine) refreshInitialSecretStatus() {
	if e.secrets == nil {
		return
	}
	e.bgWG.Add(1)
	go func() {
		defer e.bgWG.Done()
		e.secretMu.Lock()
		_, cached := e.secretStatuses[secrets.DeepSeekAPIKey]
		e.secretMu.Unlock()
		if cached {
			return
		}
		status := e.secrets.Status(secrets.DeepSeekAPIKey)
		e.secretMu.Lock()
		if existing, exists := e.secretStatuses[secrets.DeepSeekAPIKey]; exists {
			status = existing
		} else {
			e.secretStatuses[secrets.DeepSeekAPIKey] = status
		}
		e.secretMu.Unlock()

		e.updateSpeechRecognitionAvailable(status.IsConfigured)
	}()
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

// setSecret 写入或清除指定密钥，刷新缓存并在 DeepSeek 密钥变化时广播 speechRecognitionAvailable。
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

	if name == secrets.DeepSeekAPIKey {
		e.updateSpeechRecognitionAvailable(status.IsConfigured)
	}
	return status, nil
}

func (e *Engine) updateSpeechRecognitionAvailable(available bool) {
	e.doSync(func() {
		if e.speechRecognitionAvailable == available {
			return
		}
		e.speechRecognitionAvailable = available
		e.broadcastLocked(
			protocol.EventSpeechRecognitionAvailable,
			protocol.SpeechRecognitionAvailableEventData{
				SpeechRecognitionAvailable: e.speechRecognitionAvailable,
			},
		)
	})
}

// transcribeAudio 调用语音识别器将 16-bit PCM WAV 音频转为文本。
func (e *Engine) transcribeAudio(ctx context.Context, wav []byte) (string, error) {
	if e.transcriber == nil {
		return "", asr.ErrNotConfigured
	}
	return e.transcriber.Transcribe(ctx, wav)
}
