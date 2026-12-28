package asr

import (
	"context"
	"encoding/binary"
	"errors"
	"io"
	"math"
	"net/http"
	"net/http/httptest"
	"os"
	"testing"

	"github.com/maskzh/lulubot/server/internal/secrets"
)

// loadOggFixture 读取 testdata 下的 Ogg Opus 样本。
func loadOggFixture(t *testing.T, name string) []byte {
	t.Helper()
	data, err := os.ReadFile("testdata/" + name)
	if err != nil {
		t.Fatalf("读取样本 %s 失败: %v", name, err)
	}
	return data
}

// rebuildPageCRC 重算 offset 处 Ogg 页的 CRC（用于构造合法与非法用例）。
func rebuildPageCRC(data []byte, offset int) {
	end, ok := oggPageEndWithoutCRC(data, offset)
	if !ok {
		return
	}
	crc := oggPageCRC(data[offset:end])
	binary.LittleEndian.PutUint32(data[offset+22:offset+26], crc)
}

// oggPageEndWithoutCRC 按页头与段表计算页结束偏移（不校验 CRC）。
func oggPageEndWithoutCRC(data []byte, offset int) (int, bool) {
	if offset+oggPageHeaderSize > len(data) {
		return 0, false
	}
	segCount := int(data[offset+26])
	headerEnd := offset + oggPageHeaderSize + segCount
	if headerEnd > len(data) {
		return 0, false
	}
	payloadLen := 0
	for _, seg := range data[offset+27 : headerEnd] {
		payloadLen += int(seg)
	}
	if payloadLen > len(data)-headerEnd {
		return 0, false
	}
	return headerEnd + payloadLen, true
}

func TestParseOggOpusInfo_Fixtures(t *testing.T) {
	for _, name := range []string{"ffmpeg_opus.ogg", "swift_opus.ogg"} {
		t.Run(name, func(t *testing.T) {
			data := loadOggFixture(t, name)
			info, err := ParseOggOpusInfo(data)
			if err != nil {
				t.Fatalf("期望解析成功，实际报错: %v", err)
			}
			if info.Channels != 1 || info.InputSampleRate != 16_000 {
				t.Fatalf("OpusHead 字段不符: %+v", info)
			}
			if math.Abs(info.Duration()-1.0) > 0.04 {
				t.Fatalf("期望时长约 1s，实际=%v (info=%+v)", info.Duration(), info)
			}
			if info.Granule < int64(info.PreSkip) {
				t.Fatalf("granule 应不小于 preSkip: %+v", info)
			}
		})
	}

	// WAV 回归：ParseWAVInfo 仍正常。
	wav := makeTestWAV(1.5, DefaultSampleRate, DefaultChannels)
	wavInfo, err := ParseWAVInfo(wav)
	if err != nil || math.Abs(wavInfo.Duration()-1.5) > 0.001 {
		t.Fatalf("WAV 解析回归失败: info=%+v err=%v", wavInfo, err)
	}
}

func TestParseOggOpusInfo_RejectsInvalid(t *testing.T) {
	base := loadOggFixture(t, "swift_opus.ogg")

	t.Run("坏 CRC", func(t *testing.T) {
		data := append([]byte(nil), base...)
		data[len(data)-1] ^= 0xFF
		if _, err := ParseOggOpusInfo(data); !errors.Is(err, ErrUnsupportedAudio) {
			t.Fatalf("坏 CRC 应返回 ErrUnsupportedAudio，实际=%v", err)
		}
	})

	t.Run("首页 CRC 坏", func(t *testing.T) {
		data := append([]byte(nil), base...)
		data[25] ^= 0x01
		if _, err := ParseOggOpusInfo(data); !errors.Is(err, ErrUnsupportedAudio) {
			t.Fatalf("首页坏 CRC 应返回 ErrUnsupportedAudio，实际=%v", err)
		}
	})

	t.Run("截断", func(t *testing.T) {
		data := append([]byte(nil), base[:len(base)-12]...)
		if _, err := ParseOggOpusInfo(data); !errors.Is(err, ErrUnsupportedAudio) {
			t.Fatalf("截断文件应返回 ErrUnsupportedAudio，实际=%v", err)
		}
	})

	t.Run("非 OpusHead", func(t *testing.T) {
		data := append([]byte(nil), base...)
		copy(data[28:36], "NotOpus!")
		rebuildPageCRC(data, 0)
		if _, err := ParseOggOpusInfo(data); !errors.Is(err, ErrUnsupportedAudio) {
			t.Fatalf("非 OpusHead 应返回 ErrUnsupportedAudio，实际=%v", err)
		}
	})

	t.Run("缺少 BOS", func(t *testing.T) {
		data := append([]byte(nil), base...)
		data[5] &^= oggHeaderFlagBOS
		rebuildPageCRC(data, 0)
		if _, err := ParseOggOpusInfo(data); !errors.Is(err, ErrUnsupportedAudio) {
			t.Fatalf("缺少 BOS 应返回 ErrUnsupportedAudio，实际=%v", err)
		}
	})

	t.Run("版本号非法", func(t *testing.T) {
		data := append([]byte(nil), base...)
		data[28+8] = 0x10
		rebuildPageCRC(data, 0)
		if _, err := ParseOggOpusInfo(data); !errors.Is(err, ErrUnsupportedAudio) {
			t.Fatalf("版本主号非 0 应返回 ErrUnsupportedAudio，实际=%v", err)
		}
	})

	t.Run("声道数非法", func(t *testing.T) {
		data := append([]byte(nil), base...)
		data[28+9] = 7
		rebuildPageCRC(data, 0)
		if _, err := ParseOggOpusInfo(data); !errors.Is(err, ErrUnsupportedAudio) {
			t.Fatalf("非法声道数应返回 ErrUnsupportedAudio，实际=%v", err)
		}
	})

	t.Run("负 granule", func(t *testing.T) {
		data := append([]byte(nil), base...)
		last := lastOggPageOffset(t, data)
		binary.LittleEndian.PutUint64(data[last+6:last+14], ^uint64(0))
		rebuildPageCRC(data, last)
		if _, err := ParseOggOpusInfo(data); !errors.Is(err, ErrUnsupportedAudio) {
			t.Fatalf("负 granule 应返回 ErrUnsupportedAudio，实际=%v", err)
		}
	})

	t.Run("granule 小于 preSkip", func(t *testing.T) {
		data := append([]byte(nil), base...)
		last := lastOggPageOffset(t, data)
		binary.LittleEndian.PutUint64(data[last+6:last+14], 10)
		rebuildPageCRC(data, last)
		if _, err := ParseOggOpusInfo(data); !errors.Is(err, ErrUnsupportedAudio) {
			t.Fatalf("granule 小于 preSkip 应返回 ErrUnsupportedAudio，实际=%v", err)
		}
	})

	t.Run("尾部垃圾", func(t *testing.T) {
		data := append(append([]byte(nil), base...), 1, 2, 3)
		if _, err := ParseOggOpusInfo(data); !errors.Is(err, ErrUnsupportedAudio) {
			t.Fatalf("尾部附加垃圾应返回 ErrUnsupportedAudio，实际=%v", err)
		}
	})

	t.Run("超长 >120s", func(t *testing.T) {
		data := append([]byte(nil), base...)
		info, err := ParseOggOpusInfo(data)
		if err != nil {
			t.Fatalf("基础样本解析失败: %v", err)
		}
		last := lastOggPageOffset(t, data)
		binary.LittleEndian.PutUint64(data[last+6:last+14], uint64(int64(info.PreSkip)+121*48_000))
		rebuildPageCRC(data, last)
		longInfo, err := ParseOggOpusInfo(data)
		if err != nil {
			t.Fatalf("超长样本应可解析出时长，实际报错: %v", err)
		}
		if longInfo.Duration() <= MaxDuration {
			t.Fatalf("期望时长 > %.0fs，实际=%v", MaxDuration, longInfo.Duration())
		}
		sec := secrets.New(secrets.NewMemoryStore(map[string]string{secrets.DeepSeekAPIKey: "sk-ogg-long"}), nil)
		tr := NewTranscriber(sec, WithEndpoint("http://127.0.0.1:1"))
		if _, err := tr.Transcribe(context.Background(), data); !errors.Is(err, ErrTooLong) {
			t.Fatalf("超 120s 应返回 ErrTooLong，实际=%v", err)
		}
	})

	t.Run("魔数不支持", func(t *testing.T) {
		if _, err := ParseOggOpusInfo([]byte("not ogg")); !errors.Is(err, ErrUnsupportedAudio) {
			t.Fatalf("非 Ogg 应返回 ErrUnsupportedAudio，实际=%v", err)
		}
	})
}

// lastOggPageOffset 返回文件中最后一个 OggS 页的起始偏移。
func lastOggPageOffset(t *testing.T, data []byte) int {
	t.Helper()
	for i := len(data) - 4; i >= 0; i-- {
		if string(data[i:i+4]) == "OggS" {
			if end, ok := oggPageEndWithoutCRC(data, i); ok && end == len(data) {
				return i
			}
		}
	}
	t.Fatal("未找到合法末页")
	return 0
}

func TestTranscriber_OggOpusMultipart(t *testing.T) {
	ogg := loadOggFixture(t, "swift_opus.ogg")
	var gotFileName, gotPartType string
	var gotBody []byte
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mr, err := r.MultipartReader()
		if err != nil {
			t.Errorf("解析 multipart 失败: %v", err)
		} else if part, err := mr.NextPart(); err != nil {
			t.Errorf("读取 multipart 字段失败: %v", err)
		} else {
			gotFileName = part.FileName()
			gotPartType = part.Header.Get("Content-Type")
			gotBody, _ = io.ReadAll(part)
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"text":"  你好 Ogg  "}`))
	}))
	defer srv.Close()

	sec := secrets.New(secrets.NewMemoryStore(map[string]string{secrets.DeepSeekAPIKey: "sk-ogg-multipart"}), nil)
	tr := NewTranscriber(sec, WithEndpoint(srv.URL), WithHTTPClient(srv.Client()))
	text, err := tr.Transcribe(context.Background(), ogg)
	if err != nil {
		t.Fatalf("Ogg Opus 转写应成功，实际报错: %v", err)
	}
	if text != "你好 Ogg" {
		t.Fatalf("识别文本不符: %q", text)
	}
	if gotFileName != UploadOggFileName || gotPartType != UploadOggContentType {
		t.Fatalf("multipart 元信息不符: filename=%q content-type=%q", gotFileName, gotPartType)
	}
	if string(gotBody) != string(ogg) {
		t.Fatalf("上传音频字节与原始文件不一致")
	}

	// WAV 仍按 a.wav + audio/wav 发送。
	wav := makeTestWAV(1, DefaultSampleRate, DefaultChannels)
	if _, err := tr.Transcribe(context.Background(), wav); err != nil {
		t.Fatalf("WAV 转写应成功: %v", err)
	}
	if gotFileName != UploadFileName || gotPartType != UploadWAVContentType {
		t.Fatalf("WAV multipart 元信息不符: filename=%q content-type=%q", gotFileName, gotPartType)
	}
}
