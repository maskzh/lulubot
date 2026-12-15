package im

import (
	"errors"
	"fmt"
)

// 飞书长连接二进制帧（pbbp2.Frame）协议常量。
const (
	// FeishuMethodControl 控制帧类型（心跳 ping/pong 等）。
	FeishuMethodControl int32 = 0
	// FeishuMethodData 数据帧类型（事件推送与回执）。
	FeishuMethodData int32 = 1

	// FeishuHeaderType 帧头键：消息类型（ping / pong / event / card）。
	FeishuHeaderType = "type"
	// FeishuHeaderMessageID 帧头键：分片消息唯一 ID。
	FeishuHeaderMessageID = "message_id"
	// FeishuHeaderSum 帧头键：分片总数。
	FeishuHeaderSum = "sum"
	// FeishuHeaderSeq 帧头键：当前分片序号（从 0 开始）。
	FeishuHeaderSeq = "seq"
	// FeishuHeaderBizRT 帧头键：业务处理耗时（毫秒，ACK 时回传）。
	FeishuHeaderBizRT = "biz_rt"

	// FeishuTypePing 消息类型：心跳请求。
	FeishuTypePing = "ping"
	// FeishuTypePong 消息类型：心跳响应。
	FeishuTypePong = "pong"
	// FeishuTypeEvent 消息类型：事件推送。
	FeishuTypeEvent = "event"
	// FeishuTypeCard 消息类型：交互卡片回调。
	FeishuTypeCard = "card"
)

// Protobuf wire 类型常量（零第三方依赖的最小化线编解码）。
const (
	// protoWireVarint 变长整数线类型。
	protoWireVarint = 0
	// protoWireFixed64 64 位定长线类型。
	protoWireFixed64 = 1
	// protoWireLengthDelimited 长度前缀字节串线类型。
	protoWireLengthDelimited = 2
	// protoWireFixed32 32 位定长线类型。
	protoWireFixed32 = 5
)

// Protobuf 解码哨兵错误。
var (
	// ErrProtoTruncated 二进制帧数据被截断。
	ErrProtoTruncated = errors.New("protobuf 数据截断")
	// ErrProtoMalformedVarint 非法的 Varint 编码（超过 64 位）。
	ErrProtoMalformedVarint = errors.New("protobuf varint 非法")
	// ErrProtoUnsupportedWireType 不支持的 Protobuf wire 类型。
	ErrProtoUnsupportedWireType = errors.New("protobuf wire 类型不支持")
)

// FeishuFrameHeader 飞书长连接二进制帧头（pbbp2.Header）。
type FeishuFrameHeader struct {
	Key   string
	Value string
}

// FeishuFrame 飞书长连接二进制帧（pbbp2.Frame）。
type FeishuFrame struct {
	SeqID           uint64
	LogID           uint64
	Service         int32
	Method          int32
	Headers         []FeishuFrameHeader
	PayloadEncoding string
	PayloadType     string
	Payload         []byte
	LogIDNew        string
}

// HeaderValue 返回帧头中首个匹配 key 的值。
func (f FeishuFrame) HeaderValue(key string) (string, bool) {
	for _, h := range f.Headers {
		if h.Key == key {
			return h.Value, true
		}
	}
	return "", false
}

// Encode 将 FeishuFrame 编码为 Protobuf 二进制数据。
func (f FeishuFrame) Encode() []byte {
	out := make([]byte, 0, len(f.Payload)+64)
	if f.SeqID != 0 {
		out = appendVarintField(out, 1, f.SeqID)
	}
	if f.LogID != 0 {
		out = appendVarintField(out, 2, f.LogID)
	}
	if f.Service != 0 {
		out = appendVarintField(out, 3, uint64(int64(f.Service)))
	}
	if f.Method != 0 {
		out = appendVarintField(out, 4, uint64(int64(f.Method)))
	}
	for _, h := range f.Headers {
		hBuf := make([]byte, 0, len(h.Key)+len(h.Value)+8)
		if h.Key != "" {
			hBuf = appendStringField(hBuf, 1, h.Key)
		}
		if h.Value != "" {
			hBuf = appendStringField(hBuf, 2, h.Value)
		}
		out = appendBytesField(out, 5, hBuf)
	}
	if f.PayloadEncoding != "" {
		out = appendStringField(out, 6, f.PayloadEncoding)
	}
	if f.PayloadType != "" {
		out = appendStringField(out, 7, f.PayloadType)
	}
	if len(f.Payload) > 0 {
		out = appendBytesField(out, 8, f.Payload)
	}
	if f.LogIDNew != "" {
		out = appendStringField(out, 9, f.LogIDNew)
	}
	return out
}

// DecodeFeishuFrame 从 Protobuf 二进制数据解码 FeishuFrame。
func DecodeFeishuFrame(data []byte) (FeishuFrame, error) {
	r := protoReader{bytes: data}
	var frame FeishuFrame
	for !r.isAtEnd() {
		tag, err := r.readVarint()
		if err != nil {
			return FeishuFrame{}, err
		}
		fieldNumber := int(tag >> 3)
		wireType := int(tag & 0x07)
		switch {
		case fieldNumber == 1 && wireType == protoWireVarint:
			frame.SeqID, err = r.readVarint()
		case fieldNumber == 2 && wireType == protoWireVarint:
			frame.LogID, err = r.readVarint()
		case fieldNumber == 3 && wireType == protoWireVarint:
			var v uint64
			v, err = r.readVarint()
			frame.Service = int32(v)
		case fieldNumber == 4 && wireType == protoWireVarint:
			var v uint64
			v, err = r.readVarint()
			frame.Method = int32(v)
		case fieldNumber == 5 && wireType == protoWireLengthDelimited:
			var raw []byte
			raw, err = r.readLengthDelimited()
			if err == nil {
				var hdr FeishuFrameHeader
				hdr, err = decodeFeishuHeader(raw)
				if err == nil {
					frame.Headers = append(frame.Headers, hdr)
				}
			}
		case fieldNumber == 6 && wireType == protoWireLengthDelimited:
			frame.PayloadEncoding, err = r.readString()
		case fieldNumber == 7 && wireType == protoWireLengthDelimited:
			frame.PayloadType, err = r.readString()
		case fieldNumber == 8 && wireType == protoWireLengthDelimited:
			frame.Payload, err = r.readLengthDelimited()
		case fieldNumber == 9 && wireType == protoWireLengthDelimited:
			frame.LogIDNew, err = r.readString()
		default:
			err = r.skip(wireType)
		}
		if err != nil {
			return FeishuFrame{}, err
		}
	}
	return frame, nil
}

func decodeFeishuHeader(data []byte) (FeishuFrameHeader, error) {
	r := protoReader{bytes: data}
	var hdr FeishuFrameHeader
	for !r.isAtEnd() {
		tag, err := r.readVarint()
		if err != nil {
			return FeishuFrameHeader{}, err
		}
		fieldNumber := int(tag >> 3)
		wireType := int(tag & 0x07)
		switch {
		case fieldNumber == 1 && wireType == protoWireLengthDelimited:
			hdr.Key, err = r.readString()
		case fieldNumber == 2 && wireType == protoWireLengthDelimited:
			hdr.Value, err = r.readString()
		default:
			err = r.skip(wireType)
		}
		if err != nil {
			return FeishuFrameHeader{}, err
		}
	}
	return hdr, nil
}

func appendVarint(dst []byte, v uint64) []byte {
	for v >= 0x80 {
		dst = append(dst, byte((v&0x7F)|0x80))
		v >>= 7
	}
	return append(dst, byte(v))
}

func appendTag(dst []byte, fieldNumber, wireType int) []byte {
	return appendVarint(dst, uint64((fieldNumber<<3)|wireType))
}

func appendVarintField(dst []byte, fieldNumber int, v uint64) []byte {
	dst = appendTag(dst, fieldNumber, protoWireVarint)
	return appendVarint(dst, v)
}

func appendBytesField(dst []byte, fieldNumber int, value []byte) []byte {
	dst = appendTag(dst, fieldNumber, protoWireLengthDelimited)
	dst = appendVarint(dst, uint64(len(value)))
	return append(dst, value...)
}

func appendStringField(dst []byte, fieldNumber int, value string) []byte {
	dst = appendTag(dst, fieldNumber, protoWireLengthDelimited)
	dst = appendVarint(dst, uint64(len(value)))
	return append(dst, value...)
}

type protoReader struct {
	bytes  []byte
	offset int
}

func (r *protoReader) isAtEnd() bool {
	return r.offset >= len(r.bytes)
}

func (r *protoReader) readVarint() (uint64, error) {
	var result uint64
	var shift uint
	for r.offset < len(r.bytes) {
		b := r.bytes[r.offset]
		r.offset++
		if shift >= 64 || (shift == 63 && b > 1) {
			return 0, ErrProtoMalformedVarint
		}
		result |= uint64(b&0x7F) << shift
		if (b & 0x80) == 0 {
			return result, nil
		}
		shift += 7
	}
	return 0, ErrProtoTruncated
}

func (r *protoReader) readLengthDelimited() ([]byte, error) {
	rawLen, err := r.readVarint()
	if err != nil {
		return nil, err
	}
	remaining := uint64(len(r.bytes) - r.offset)
	if rawLen > remaining {
		return nil, ErrProtoTruncated
	}
	n := int(rawLen)
	slice := make([]byte, n)
	copy(slice, r.bytes[r.offset:r.offset+n])
	r.offset += n
	return slice, nil
}

func (r *protoReader) readString() (string, error) {
	b, err := r.readLengthDelimited()
	if err != nil {
		return "", err
	}
	return string(b), nil
}

func (r *protoReader) skip(wireType int) error {
	switch wireType {
	case protoWireVarint:
		_, err := r.readVarint()
		return err
	case protoWireFixed64:
		if r.offset+8 > len(r.bytes) {
			return ErrProtoTruncated
		}
		r.offset += 8
		return nil
	case protoWireLengthDelimited:
		_, err := r.readLengthDelimited()
		return err
	case protoWireFixed32:
		if r.offset+4 > len(r.bytes) {
			return ErrProtoTruncated
		}
		r.offset += 4
		return nil
	default:
		return fmt.Errorf("%w：%d", ErrProtoUnsupportedWireType, wireType)
	}
}
