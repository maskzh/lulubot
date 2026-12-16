//go:build darwin

package mcp

import (
	"context"
	"os/exec"
	"strconv"
	"strings"
	"time"
)

// macOS 进程信息查询超时常量。
const (
	// darwinProcQueryTimeout 单次查询父进程或工作目录的超时上限。
	darwinProcQueryTimeout = 500 * time.Millisecond
)

// ancestorWorkingDirectory 在 macOS 下通过 lsof 读取指定进程工作目录（纯标准库无 cgo 依赖）。
func ancestorWorkingDirectory(pid int) string {
	ctx, cancel := context.WithTimeout(context.Background(), darwinProcQueryTimeout)
	defer cancel()
	out, err := exec.CommandContext(ctx, "lsof", "-a", "-d", "cwd", "-Fn", "-p", strconv.Itoa(pid)).Output()
	if err != nil {
		return ""
	}
	for _, line := range strings.Split(string(out), "\n") {
		if strings.HasPrefix(line, "n") && len(line) > 1 {
			return strings.TrimSpace(line[1:])
		}
	}
	return ""
}

// ancestorParentPID 在 macOS 下通过 ps 查询指定进程的父进程 PID。
func ancestorParentPID(pid int) int {
	ctx, cancel := context.WithTimeout(context.Background(), darwinProcQueryTimeout)
	defer cancel()
	out, err := exec.CommandContext(ctx, "ps", "-o", "ppid=", "-p", strconv.Itoa(pid)).Output()
	if err != nil {
		return 0
	}
	ppid, err := strconv.Atoi(strings.TrimSpace(string(out)))
	if err != nil {
		return 0
	}
	return ppid
}
