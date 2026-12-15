package asr

import (
	"encoding/binary"
	"fmt"
)

// WAV PCM 音频格式常量。
const (
	// DefaultSampleRate 语音识别默认采样率（Hz）。
	DefaultSampleRate = 16_000
	// DefaultChannels 语音识别默认声道数（单声道）。
	DefaultChannels = 1
	// BitsPerSample 语音识别要求的单采样位深（16-bit）。
	BitsPerSample = 16
	// WAVHeaderSize 标准 PCM WAV 文件头长度（字节）。
	WAVHeaderSize = 44
	// pcmFormatTag WAV fmt 子块中线性 PCM 格式标识值。
	pcmFormatTag = 1
	// fmtChunkSize 标准 PCM fmt 子块最小数据长度（字节）。
	fmtChunkSize = 16
	// riffChunkHeaderSize RIFF 子块头长度（4 字节 ID + 4 字节长度）。
	riffChunkHeaderSize = 8
	// riffBodyOffset RIFF 文件中首个子块的起始字节偏移（跳过 RIFF + 总长 + WAVE）。
	riffBodyOffset = 12
)

// WAVInfo 从 PCM WAV 文件头解析出的音频元信息。
type WAVInfo struct {
	SampleRate    int
	Channels      int
	BitsPerSample int
	// DataSize PCM 有效数据字节数。
	DataSize int
}

// Duration 返回该 WAV 音频的时长（秒）。
func (i WAVInfo) Duration() float64 {
	bytesPerSecond := i.SampleRate * i.Channels * i.BitsPerSample / 8
	if bytesPerSecond <= 0 {
		return 0
	}
	return float64(i.DataSize) / float64(bytesPerSecond)
}

// EncodeWAV 为 16-bit 小端 PCM 裸数据封装标准 44 字节 RIFF/WAVE 头。
func EncodeWAV(pcm []byte, sampleRate, channels int) []byte {
	if sampleRate <= 0 {
		sampleRate = DefaultSampleRate
	}
	if channels <= 0 {
		channels = DefaultChannels
	}
	blockAlign := channels * BitsPerSample / 8
	out := make([]byte, WAVHeaderSize+len(pcm))
	copy(out[0:4], "RIFF")
	binary.LittleEndian.PutUint32(out[4:8], uint32(36+len(pcm)))
	copy(out[8:12], "WAVE")
	copy(out[12:16], "fmt ")
	binary.LittleEndian.PutUint32(out[16:20], fmtChunkSize)
	binary.LittleEndian.PutUint16(out[20:22], pcmFormatTag)
	binary.LittleEndian.PutUint16(out[22:24], uint16(channels))
	binary.LittleEndian.PutUint32(out[24:28], uint32(sampleRate))
	binary.LittleEndian.PutUint32(out[28:32], uint32(sampleRate*blockAlign))
	binary.LittleEndian.PutUint16(out[32:34], uint16(blockAlign))
	binary.LittleEndian.PutUint16(out[34:36], BitsPerSample)
	copy(out[36:40], "data")
	binary.LittleEndian.PutUint32(out[40:44], uint32(len(pcm)))
	copy(out[44:], pcm)
	return out
}

// ParseWAVInfo 校验并解析 16-bit PCM WAV 文件头（按子块查找 fmt 与 data，兼容 LIST 等附加子块）。
func ParseWAVInfo(data []byte) (WAVInfo, error) {
	if len(data) < WAVHeaderSize || string(data[0:4]) != "RIFF" || string(data[8:12]) != "WAVE" {
		return WAVInfo{}, ErrUnsupportedAudio
	}

	var (
		hasFmt        bool
		formatTag     uint16
		channels      int
		sampleRate    int
		bitsPerSample int
	)

	offset := riffBodyOffset
	for offset+riffChunkHeaderSize <= len(data) {
		id := string(data[offset : offset+4])
		rawSize := uint64(binary.LittleEndian.Uint32(data[offset+4 : offset+8]))
		body := offset + riffChunkHeaderSize
		remaining := uint64(len(data) - body)

		if id == "fmt " && rawSize >= fmtChunkSize && rawSize <= remaining {
			formatTag = binary.LittleEndian.Uint16(data[body : body+2])
			channels = int(binary.LittleEndian.Uint16(data[body+2 : body+4]))
			sampleRate = int(binary.LittleEndian.Uint32(data[body+4 : body+8]))
			bitsPerSample = int(binary.LittleEndian.Uint16(data[body+14 : body+16]))
			hasFmt = true
		} else if id == "data" && hasFmt {
			if formatTag != pcmFormatTag || bitsPerSample != BitsPerSample || sampleRate <= 0 || channels <= 0 {
				return WAVInfo{}, ErrUnsupportedAudio
			}
			dataSize := int(min(rawSize, remaining))
			return WAVInfo{
				SampleRate:    sampleRate,
				Channels:      channels,
				BitsPerSample: bitsPerSample,
				DataSize:      dataSize,
			}, nil
		}

		// RIFF 子块按偶数字节对齐，防止大长度导致溢出。
		padded := rawSize + (rawSize & 1)
		if padded > remaining {
			break
		}
		offset = body + int(padded)
	}

	return WAVInfo{}, fmt.Errorf("%w", ErrUnsupportedAudio)
}
