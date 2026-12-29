package adapter

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"github.com/maskzh/lulubot/server/internal/memory"
	"github.com/maskzh/lulubot/server/internal/protocol"
)

func TestWriteMemoryBootScriptRecallLimitByNamespace(t *testing.T) {
	tmp := t.TempDir()
	workspace := filepath.Join(tmp, "ws")
	if err := os.MkdirAll(workspace, 0o755); err != nil {
		t.Fatal(err)
	}
	logPath := filepath.Join(tmp, "calls.log")
	fakeMem := filepath.Join(tmp, "fake-ai-memory")
	script := "#!/bin/sh\nprintf '%s %s\\n' \"$4\" \"$6\" >> " + shellQuoted(logPath) + "\nprintf 'mem:%s\\n' \"$4\"\n"
	if err := os.WriteFile(fakeMem, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	loc := memory.Location{
		Database: filepath.Join(tmp, "memory.db"),
		Home:     filepath.Join(tmp, "home"),
	}
	if err := os.WriteFile(loc.Database, []byte("x"), 0o644); err != nil {
		t.Fatal(err)
	}
	projectNS := protocol.ProjectMemoryNamespacePrefix + "p1"
	if err := WriteMemoryBootScript([]string{"bot-alpha", projectNS, memory.SharedNamespace}, fakeMem, loc, workspace); err != nil {
		t.Fatalf("写入记忆召回脚本失败: %v", err)
	}
	out, err := exec.Command(MemoryBootScriptPath(workspace)).Output()
	if err != nil {
		t.Fatalf("执行记忆召回脚本失败: %v", err)
	}
	if !strings.Contains(string(out), "mem:bot-alpha") || !strings.Contains(string(out), "mem:"+projectNS) {
		t.Fatalf("召回输出应符合预期: %q", string(out))
	}
	raw, err := os.ReadFile(logPath)
	if err != nil {
		t.Fatalf("读取 fake ai-memory 调用记录失败: %v", err)
	}
	want := "bot-alpha 10\n" + projectNS + " 50\n" + memory.SharedNamespace + " 10\n"
	if string(raw) != want {
		t.Fatalf("召回参数不符:\n实际:\n%s期望:\n%s", string(raw), want)
	}
}
