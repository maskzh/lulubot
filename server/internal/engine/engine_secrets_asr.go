package engine

import (
	"context"

	"github.com/maskzh/lulubot/server/internal/asr"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/secrets"
)

// refreshInitialSecretStatus 在后台读取持久化密钥存储并同步语音识别可用状态（避免启动阶段阻塞主循环）。
func (e *Engine) refreshInitialSecretStatus() {
	if e.secrets == nil {
		return
	}
	e.bgWG.Add(1)
	go func() {
		defer e.bgWG.Done()
		e.secretMu.Lock()
		if _, cached := e.secretStatuses[secrets.DeepSeekAPIKey]; cached {
			e.secretMu.Unlock()
			return
		}
		status := e.secrets.Status(secrets.DeepSeekAPIKey)
		if _, cached := e.secretStatuses[secrets.DeepSeekAPIKey]; !cached {
			e.secretStatuses[secrets.DeepSeekAPIKey] = status
		} else {
			status = e.secretStatuses[secrets.DeepSeekAPIKey]
		}
		e.secretMu.Unlock()

		e.updateSpeechRecognitionAvailable(status.IsConfigured)
	}()
}

// secretStatus 查询指定密钥的配置状态（优先命中缓存，绝不返回明文）。
func (e *Engine) secretStatus(name string) protocol.SecretStatus {
	if e.secrets == nil {
		return protocol.SecretStatus{IsConfigured: false}
	}
	e.secretMu.Lock()
	defer e.secretMu.Unlock()
	if cached, ok := e.secretStatuses[name]; ok {
		return cached
	}
	status := e.secrets.Status(name)
	e.secretStatuses[name] = status
	return status
}

// setSecret 写入或清除指定密钥，刷新缓存并在 DeepSeek 密钥变化时广播 speechRecognitionAvailable。
func (e *Engine) setSecret(name string, value *string) (protocol.SecretStatus, error) {
	if e.secrets == nil {
		return protocol.SecretStatus{}, secrets.ErrStorageUnavailable
	}
	e.secretMu.Lock()
	if err := e.secrets.Set(name, value); err != nil {
		e.secretMu.Unlock()
		return protocol.SecretStatus{}, err
	}
	status := e.secrets.Status(name)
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
