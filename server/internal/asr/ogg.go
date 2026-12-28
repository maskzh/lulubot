package asr

import (
	"bytes"
	"encoding/binary"
)

// Ogg Opus 解析常量。
const (
	// oggPageHeaderSize Ogg 页固定头长度（不含段表，字节）。
	oggPageHeaderSize = 27
	// oggHeaderFlagBOS 页头 BOS（逻辑流起始）标志位。
	oggHeaderFlagBOS = 0x02
	// opusHeadMinSize OpusHead 最小长度（字节）。
	opusHeadMinSize = 19
	// opusGranuleSampleRate Opus granule 时长换算固定采样率（Hz，始终按 48 kHz 计）。
	opusGranuleSampleRate = 48_000
	// oggCRCPolynomial Ogg 页校验 CRC32 多项式（MSB 优先，不位反转）。
	oggCRCPolynomial = 0x04C11DB7
)

// OggOpusInfo 从 Ogg Opus 文件解析出的音频元信息。
type OggOpusInfo struct {
	Channels        int
	PreSkip         int
	InputSampleRate int
	// Granule 末页 granule position（按 48 kHz 计的累计解码样本数，含 pre_skip）。
	Granule int64
}

// Duration 返回该 Ogg Opus 音频的时长（秒），按 granule 始终 48 kHz 换算。
func (i OggOpusInfo) Duration() float64 {
	samples := i.Granule - int64(i.PreSkip)
	if samples <= 0 {
		return 0
	}
	return float64(samples) / opusGranuleSampleRate
}

// oggCRCTable Ogg CRC32 查表（多项式 0x04C11DB7，MSB 优先）。
var oggCRCTable = makeOggCRCTable()

func makeOggCRCTable() [256]uint32 {
	var table [256]uint32
	for i := 0; i < 256; i++ {
		r := uint32(i) << 24
		for bit := 0; bit < 8; bit++ {
			if r&0x80000000 != 0 {
				r = (r << 1) ^ oggCRCPolynomial
			} else {
				r <<= 1
			}
		}
		table[i] = r
	}
	return table
}

// oggPageCRC 计算整页 Ogg CRC32：页内校验和字段（偏移 22..25）按 0 参与计算。
func oggPageCRC(page []byte) uint32 {
	var crc uint32
	for idx, b := range page {
		if idx >= 22 && idx < 26 {
			b = 0
		}
		crc = crc<<8 ^ oggCRCTable[byte(crc>>24)^b]
	}
	return crc
}

// oggPageEnd 校验 offset 处的 Ogg 页并返回页结束偏移；页头、段表、负载越界或 CRC 不符时返回 false。
func oggPageEnd(data []byte, offset int) (int, bool) {
	if offset < 0 || offset+oggPageHeaderSize > len(data) {
		return 0, false
	}
	if string(data[offset:offset+4]) != "OggS" || data[offset+4] != 0 {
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
	end := headerEnd + payloadLen
	if binary.LittleEndian.Uint32(data[offset+22:offset+26]) != oggPageCRC(data[offset:end]) {
		return 0, false
	}
	return end, true
}

// ParseOggOpusInfo 严格校验并解析 Ogg Opus 文件：首页须为 BOS + OpusHead，末页 granule 换算时长（48 kHz）。
func ParseOggOpusInfo(data []byte) (OggOpusInfo, error) {
	if len(data) < oggPageHeaderSize || string(data[0:4]) != "OggS" {
		return OggOpusInfo{}, ErrUnsupportedAudio
	}
	if data[5]&oggHeaderFlagBOS == 0 {
		return OggOpusInfo{}, ErrUnsupportedAudio
	}
	firstEnd, ok := oggPageEnd(data, 0)
	if !ok {
		return OggOpusInfo{}, ErrUnsupportedAudio
	}
	segCount := int(data[26])
	payload := data[oggPageHeaderSize+segCount : firstEnd]
	if len(payload) < opusHeadMinSize || string(payload[0:8]) != "OpusHead" {
		return OggOpusInfo{}, ErrUnsupportedAudio
	}
	// 版本主号（高 4 位）必须为 0，低 4 位兼容不同次版本。
	if payload[8]>>4 != 0 {
		return OggOpusInfo{}, ErrUnsupportedAudio
	}
	channels := int(payload[9])
	if channels != 1 && channels != 2 {
		return OggOpusInfo{}, ErrUnsupportedAudio
	}
	preSkip := int(binary.LittleEndian.Uint16(payload[10:12]))
	inputSampleRate := int(binary.LittleEndian.Uint32(payload[12:16]))

	lastOffset := -1
	for searchEnd := len(data); searchEnd > 0; {
		idx := bytes.LastIndex(data[:searchEnd], []byte("OggS"))
		if idx < 0 {
			break
		}
		end, ok := oggPageEnd(data, idx)
		if ok && end == len(data) {
			lastOffset = idx
			break
		}
		searchEnd = idx
	}
	if lastOffset < 0 {
		return OggOpusInfo{}, ErrUnsupportedAudio
	}
	granule := int64(binary.LittleEndian.Uint64(data[lastOffset+6 : lastOffset+14]))
	if granule < 0 || granule < int64(preSkip) {
		return OggOpusInfo{}, ErrUnsupportedAudio
	}
	return OggOpusInfo{
		Channels:        channels,
		PreSkip:         preSkip,
		InputSampleRate: inputSampleRate,
		Granule:         granule,
	}, nil
}
