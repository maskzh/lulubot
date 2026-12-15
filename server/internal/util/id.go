package util

import (
	"crypto/rand"
	"encoding/hex"
	"fmt"
)

// 随机标识生成常量。
const (
	// uuidByteCount UUID v4 所需的随机字节数。
	uuidByteCount = 16
	// uuidVersionMask 清除 UUID 版本号高 4 位的掩码。
	uuidVersionMask = 0x0f
	// uuidVersion4Bits UUID v4 版本标记位。
	uuidVersion4Bits = 0x40
	// uuidVariantMask 清除 UUID 变体高 2 位的掩码。
	uuidVariantMask = 0x3f
	// uuidVariantRFC4122Bits RFC 4122 变体标记位。
	uuidVariantRFC4122Bits = 0x80
)

// NewUUID 生成符合 RFC 4122 的小写随机 UUID v4 字符串。
func NewUUID() string {
	var b [uuidByteCount]byte
	_, _ = rand.Read(b[:])
	b[6] = (b[6] & uuidVersionMask) | uuidVersion4Bits
	b[8] = (b[8] & uuidVariantMask) | uuidVariantRFC4122Bits
	return fmt.Sprintf("%08x-%04x-%04x-%04x-%012x",
		b[0:4], b[4:6], b[6:8], b[8:10], b[10:16])
}

// RandomHex 生成 nBytes 字节加密随机数据对应的小写十六进制字符串（长度为 2*nBytes）。
func RandomHex(nBytes int) string {
	if nBytes <= 0 {
		return ""
	}
	buf := make([]byte, nBytes)
	_, _ = rand.Read(buf)
	return hex.EncodeToString(buf)
}
