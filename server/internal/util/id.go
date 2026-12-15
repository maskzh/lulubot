package util

import (
	"crypto/rand"
	"encoding/hex"

	"github.com/google/uuid"
)

// NewUUID 生成符合 RFC 4122 的小写随机 UUID v4 字符串。
func NewUUID() string {
	return uuid.NewString()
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
