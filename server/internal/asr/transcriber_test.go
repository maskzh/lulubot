package asr

import (
	"context"
	"encoding/binary"
	"errors"
	"io"
	"math"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/secrets"
)

func makeTestWAV(seconds float64, sampleRate, channels int) []byte {
	bytesPerSecond := sampleRate * channels * BitsPerSample / 8
	n := int(math.Round(seconds * float64(bytesPerSecond)))
	if n%2 != 0 {
		n++
	}
	return EncodeWAV(make([]byte, n), sampleRate, channels)
}

func TestParseWAVInfo_ValidAndWithListChunk(t *testing.T) {
	wav := makeTestWAV(2.5, DefaultSampleRate, DefaultChannels)
	info, err := ParseWAVInfo(wav)
	if err != nil {
		t.Fatalf("期望合法 WAV 解析成功，实际报错：%v", err)
	}
	if info.SampleRate != DefaultSampleRate || info.Channels != DefaultChannels || info.BitsPerSample != BitsPerSample {
		t.Fatalf("WAV 元信息不匹配：%+v", info)
	}
	if math.Abs(info.Duration()-2.5) > 0.001 {
		t.Fatalf("期望时长约 2.5s，实际=%v", info.Duration())
	}

	// 构造在 fmt 与 data 之间包含奇数长度 LIST 子块的 WAV，验证偶数字节对齐跳转。
	var withList []byte
	withList = append(withList, wav[:36]...)
	listPayload := []byte("abc") // 3 字节奇数长度 + 1 字节填充
	withList = append(withList, []byte("LIST")...)
	var sizeBuf [4]byte
	binary.LittleEndian.PutUint32(sizeBuf[:], uint32(len(listPayload)))
	withList = append(withList, sizeBuf[:]...)
	withList = append(withList, listPayload...)
	withList = append(withList, 0) // 偶数对齐补齐字节
	withList = append(withList, wav[36:]...)
	binary.LittleEndian.PutUint32(withList[4:8], uint32(len(withList)-8))

	info2, err := ParseWAVInfo(withList)
	if err != nil {
		t.Fatalf("含 LIST 子块的 WAV 应解析成功，实际报错：%v", err)
	}
	if info2.DataSize != info.DataSize {
		t.Fatalf("含 LIST 子块的 WAV dataSize 不匹配：got=%d want=%d", info2.DataSize, info.DataSize)
	}
}

func TestParseWAVInfo_RejectsInvalid(t *testing.T) {
	// 非 RIFF 文件。
	if _, err := ParseWAVInfo([]byte("not a wav file")); !errors.Is(err, ErrUnsupportedAudio) {
		t.Fatalf("期望 ErrUnsupportedAudio，实际=%v", err)
	}

	// 非 PCM（如 IEEE float tag = 3）。
	floatWav := makeTestWAV(1, DefaultSampleRate, DefaultChannels)
	binary.LittleEndian.PutUint16(floatWav[20:22], 3)
	if _, err := ParseWAVInfo(floatWav); !errors.Is(err, ErrUnsupportedAudio) {
		t.Fatalf("非 PCM WAV 应返回 ErrUnsupportedAudio，实际=%v", err)
	}

	// 非 16-bit（如 8-bit）。
	wav8 := makeTestWAV(1, DefaultSampleRate, DefaultChannels)
	binary.LittleEndian.PutUint16(wav8[34:36], 8)
	if _, err := ParseWAVInfo(wav8); !errors.Is(err, ErrUnsupportedAudio) {
		t.Fatalf("8-bit WAV 应返回 ErrUnsupportedAudio，实际=%v", err)
	}
}

func TestTranscriber_ValidationErrors(t *testing.T) {
	ctx := context.Background()

	// 未配置密钥。
	emptySec := secrets.New(secrets.NewMemoryStore(nil), nil)
	tr := NewTranscriber(emptySec)
	if _, err := tr.Transcribe(ctx, makeTestWAV(1, DefaultSampleRate, DefaultChannels)); !errors.Is(err, ErrNotConfigured) {
		t.Fatalf("未配置密钥应返回 ErrNotConfigured，实际=%v", err)
	}

	sec := secrets.New(secrets.NewMemoryStore(map[string]string{
		secrets.DeepSeekAPIKey: "sk-test-secret",
	}), nil)
	tr = NewTranscriber(sec)

	// 非法音频。
	if _, err := tr.Transcribe(ctx, []byte("invalid")); !errors.Is(err, ErrUnsupportedAudio) {
		t.Fatalf("非法音频应返回 ErrUnsupportedAudio，实际=%v", err)
	}

	// 体积超限（> 8 MiB）。
	oversized := EncodeWAV(make([]byte, MaxBytes+2), 48_000, 2)
	if _, err := tr.Transcribe(ctx, oversized); !errors.Is(err, ErrTooLarge) {
		t.Fatalf("超 8 MiB 应返回 ErrTooLarge，实际=%v", err)
	}

	// 时长超限（> 120s，但体积小于 8 MiB：16kHz 单声道 16-bit 121s 仅约 3.87 MiB）。
	tooLong := makeTestWAV(121, DefaultSampleRate, DefaultChannels)
	if _, err := tr.Transcribe(ctx, tooLong); !errors.Is(err, ErrTooLong) {
		t.Fatalf("超 120s 应返回 ErrTooLong，实际=%v", err)
	}
}

func TestTranscriber_RetryAndSuccess(t *testing.T) {
	const apiKey = "sk-deepseek-retry-key"
	var attempts atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			t.Errorf("期望 POST，实际=%s", r.Method)
		}
		if got := r.Header.Get("Authorization"); got != "Bearer "+apiKey {
			t.Errorf("Authorization 不匹配：got=%q", got)
		}
		mr, err := r.MultipartReader()
		if err != nil {
			t.Errorf("解析 multipart 失败：%v", err)
		} else {
			part, err := mr.NextPart()
			if err != nil {
				t.Errorf("读取 multipart 字段失败：%v", err)
			} else {
				if part.FormName() != UploadFieldName || part.FileName() != UploadFileName {
					t.Errorf("multipart 字段/文件名不匹配：name=%q file=%q", part.FormName(), part.FileName())
				}
				_, _ = io.ReadAll(part)
			}
		}

		n := attempts.Add(1)
		switch n {
		case 1:
			w.WriteHeader(http.StatusTooManyRequests)
			_, _ = w.Write([]byte(`{"error":{"message":"rate limit"}}`))
		case 2:
			w.WriteHeader(http.StatusServiceUnavailable)
			_, _ = w.Write([]byte(`{"message":"busy"}`))
		default:
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"request_id":"req-1","text":"  你好，鹿鹿  ","duration_ms":1000}`))
		}
	}))
	defer srv.Close()

	var delays []time.Duration
	sec := secrets.New(secrets.NewMemoryStore(map[string]string{
		secrets.DeepSeekAPIKey: apiKey,
	}), nil)
	tr := NewTranscriber(
		sec,
		WithEndpoint(srv.URL),
		WithHTTPClient(srv.Client()),
		WithSleep(func(_ context.Context, d time.Duration) error {
			delays = append(delays, d)
			return nil
		}),
	)

	text, err := tr.Transcribe(context.Background(), makeTestWAV(1, DefaultSampleRate, DefaultChannels))
	if err != nil {
		t.Fatalf("重试恢复应成功，实际报错：%v", err)
	}
	if text != "你好，鹿鹿" {
		t.Fatalf("期望识别文本 '你好，鹿鹿'，实际=%q", text)
	}
	if attempts.Load() != 3 {
		t.Fatalf("期望总计请求 3 次，实际=%d", attempts.Load())
	}
	wantDelays := []time.Duration{500 * time.Millisecond, 1000 * time.Millisecond}
	if len(delays) != len(wantDelays) || delays[0] != wantDelays[0] || delays[1] != wantDelays[1] {
		t.Fatalf("指数退避间隔不匹配：got=%v want=%v", delays, wantDelays)
	}
}

func TestTranscriber_NoSecretLeakInErrorsAndBadResponse(t *testing.T) {
	const apiKey = "sk-never-leak-this-secret-999"

	// 服务端在错误响应里原样回显密钥，客户端错误信息也必须脱敏。
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusUnauthorized)
		_, _ = w.Write([]byte(`{"error":{"message":"invalid key ` + apiKey + `"}}`))
	}))
	defer srv.Close()

	sec := secrets.New(secrets.NewMemoryStore(map[string]string{
		secrets.DeepSeekAPIKey: apiKey,
	}), nil)
	tr := NewTranscriber(sec, WithEndpoint(srv.URL), WithHTTPClient(srv.Client()))

	_, err := tr.Transcribe(context.Background(), makeTestWAV(1, DefaultSampleRate, DefaultChannels))
	if err == nil {
		t.Fatal("期望返回 HTTP 错误")
	}
	var httpErr *HTTPError
	if !errors.As(err, &httpErr) || httpErr.Status != http.StatusUnauthorized {
		t.Fatalf("期望 HTTPError(401)，实际=%v", err)
	}
	if strings.Contains(err.Error(), apiKey) {
		t.Fatalf("错误信息泄露了密钥：%s", err.Error())
	}

	// 200 但缺 text 字段 -> ErrBadResponse。
	badSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(`{"request_id":"req-2"}`))
	}))
	defer badSrv.Close()

	tr2 := NewTranscriber(sec, WithEndpoint(badSrv.URL), WithHTTPClient(badSrv.Client()))
	if _, err := tr2.Transcribe(context.Background(), makeTestWAV(1, DefaultSampleRate, DefaultChannels)); !errors.Is(err, ErrBadResponse) {
		t.Fatalf("期望 ErrBadResponse，实际=%v", err)
	}
}

func TestTranscriber_ProviderEndpoints(t *testing.T) {
	const apiKey = "sk-custom-provider-123"
	var auth, gotPath string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		auth = r.Header.Get("Authorization")
		gotPath = r.URL.Path
		mr, err := r.MultipartReader()
		if err != nil {
			t.Errorf("解析 multipart 失败：%v", err)
		} else {
			part, err := mr.NextPart()
			if err == nil {
				if part.FormName() != UploadFieldName || part.FileName() != UploadFileName {
					t.Errorf("multipart 字段/文件名不匹配：name=%q file=%q", part.FormName(), part.FileName())
				}
				_, _ = io.ReadAll(part)
			}
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"text":"  你好 Magpie  "}`))
	}))
	defer srv.Close()

	// Magpie 提供商：Base URL 覆盖后拼接 /audio/transcriptions，API Key 可选（不配时不发 Authorization）。
	sec := secrets.New(secrets.NewMemoryStore(nil), nil)
	tr := NewTranscriber(sec,
		WithConfig(Config{Provider: ProviderMagpie, BaseURL: srv.URL + "/v1"}),
		WithHTTPClient(srv.Client()),
	)
	text, err := tr.Transcribe(context.Background(), makeTestWAV(1, DefaultSampleRate, DefaultChannels))
	if err != nil {
		t.Fatalf("Magpie 提供商应成功：%v", err)
	}
	if text != "你好 Magpie" || gotPath != "/v1/audio/transcriptions" {
		t.Fatalf("结果不符：text=%q path=%q", text, gotPath)
	}
	if auth != "" {
		t.Fatalf("未配置密钥时不应发送 Authorization，实际=%q", auth)
	}

	// 已填写完整转写地址时原样使用。
	tr.SetConfig(Config{Provider: ProviderMagpie, BaseURL: srv.URL + "/v1/audio/transcriptions/"})
	if _, err := tr.Transcribe(context.Background(), makeTestWAV(1, DefaultSampleRate, DefaultChannels)); err != nil {
		t.Fatalf("完整转写地址应成功：%v", err)
	}
	if gotPath != "/v1/audio/transcriptions" {
		t.Fatalf("完整转写地址不应重复拼接，实际=%q", gotPath)
	}

	// 配置 Magpie 的可选 API Key 后按 Bearer 发送。
	secMagpie := secrets.New(secrets.NewMemoryStore(map[string]string{secrets.MagpieAPIKey: apiKey}), nil)
	trMagpie := NewTranscriber(secMagpie,
		WithConfig(Config{Provider: ProviderMagpie, BaseURL: srv.URL + "/v1"}),
		WithHTTPClient(srv.Client()),
	)
	if _, err := trMagpie.Transcribe(context.Background(), makeTestWAV(1, DefaultSampleRate, DefaultChannels)); err != nil {
		t.Fatalf("Magpie 携带可选密钥应成功：%v", err)
	}
	if auth != "Bearer "+apiKey {
		t.Fatalf("应携带 Bearer 密钥，实际=%q", auth)
	}

	// DeepSeek 提供商同样允许覆盖 Base URL：在其后拼接 /tools/asr。
	secDeepSeek := secrets.New(secrets.NewMemoryStore(map[string]string{secrets.DeepSeekAPIKey: apiKey}), nil)
	trDeepSeek := NewTranscriber(secDeepSeek,
		WithConfig(Config{Provider: ProviderDeepSeek, BaseURL: srv.URL + "/deepseek/v1"}),
		WithHTTPClient(srv.Client()),
	)
	if _, err := trDeepSeek.Transcribe(context.Background(), makeTestWAV(1, DefaultSampleRate, DefaultChannels)); err != nil {
		t.Fatalf("DeepSeek 覆盖 Base URL 应成功：%v", err)
	}
	if gotPath != "/deepseek/v1/tools/asr" || auth != "Bearer "+apiKey {
		t.Fatalf("DeepSeek 请求参数不符：path=%q auth=%q", gotPath, auth)
	}
}

func TestTranscriber_ProviderValidation(t *testing.T) {
	ctx := context.Background()
	wav := makeTestWAV(1, DefaultSampleRate, DefaultChannels)

	// DeepSeek 缺少 API Key。
	tr := NewTranscriber(secrets.New(secrets.NewMemoryStore(nil), nil))
	if _, err := tr.Transcribe(ctx, wav); !errors.Is(err, ErrNotConfigured) {
		t.Fatalf("缺少 API Key 应返回 ErrNotConfigured，实际=%v", err)
	}

	// 不支持的提供商。
	sec := secrets.New(secrets.NewMemoryStore(nil), nil)
	tr = NewTranscriber(sec, WithConfig(Config{Provider: "unknown", BaseURL: "http://127.0.0.1:1"}))
	if _, err := tr.Transcribe(ctx, wav); !errors.Is(err, ErrUnsupportedProvider) {
		t.Fatalf("未知提供商应返回 ErrUnsupportedProvider，实际=%v", err)
	}
}
