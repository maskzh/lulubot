package store

import (
	"os"
	"path/filepath"
	"testing"
)

func TestSubagentDeliverablePathInSubagentsDir(t *testing.T) {
	st := openFreshSQLStoreForTest(t, t.TempDir())
	rootID := "prj-board-deliverable"
	got := st.SubagentDeliverablePath(rootID, "sub-abc")
	want := filepath.Join(st.RootDir(), "projects", rootID, "subagents", "subagent-sub-abc.md")
	if got != want {
		t.Fatalf("交付文件路径应为 %s，实际 %s", want, got)
	}
	if st.SubagentDeliverablePath("bad/root", "sub-abc") != "" || st.SubagentDeliverablePath(rootID, "../evil") != "" {
		t.Fatalf("非法参数应返回空路径")
	}
	dir := filepath.Join(st.RootDir(), "projects", rootID, "subagents")
	if err := st.EnsureSubagentDeliverableDir(rootID); err != nil {
		t.Fatalf("创建交付文件目录失败: %v", err)
	}
	if info, err := os.Stat(dir); err != nil || !info.IsDir() {
		t.Fatalf("应创建 subagents 目录: err=%v", err)
	}
	if err := st.EnsureSubagentDeliverableDir(rootID); err != nil {
		t.Fatalf("重复创建交付文件目录应幂等: %v", err)
	}
}
