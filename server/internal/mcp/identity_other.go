//go:build !linux && !darwin

package mcp

// ancestorWorkingDirectory 非 Linux/macOS 平台的占位实现。
func ancestorWorkingDirectory(_ int) string {
	return ""
}

// ancestorParentPID 非 Linux/macOS 平台的占位实现。
func ancestorParentPID(_ int) int {
	return 0
}
