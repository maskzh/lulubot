//go:build linux

package mcp

import (
	"os"
	"strconv"
	"strings"
)

// ancestorWorkingDirectory 在 Linux 下通过 /proc/<pid>/cwd 读取指定进程工作目录。
func ancestorWorkingDirectory(pid int) string {
	target, err := os.Readlink("/proc/" + strconv.Itoa(pid) + "/cwd")
	if err != nil {
		return ""
	}
	return target
}

// ancestorParentPID 在 Linux 下从 /proc/<pid>/stat 解析父进程 PID。
func ancestorParentPID(pid int) int {
	data, err := os.ReadFile("/proc/" + strconv.Itoa(pid) + "/stat")
	if err != nil {
		return 0
	}
	text := string(data)
	closeIdx := strings.LastIndex(text, ")")
	if closeIdx < 0 || closeIdx+1 >= len(text) {
		return 0
	}
	fields := strings.Fields(text[closeIdx+1:])
	if len(fields) < 2 {
		return 0
	}
	ppid, err := strconv.Atoi(fields[1])
	if err != nil {
		return 0
	}
	return ppid
}
