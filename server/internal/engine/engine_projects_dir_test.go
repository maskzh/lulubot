package engine

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// withDefaultProjectRoot 将默认项目根目录替换为临时目录，避免单测写入真实 ~/Documents
func withDefaultProjectRoot(t *testing.T, root string) {
	t.Helper()
	old := defaultProjectRootDir
	defaultProjectRootDir = func() string { return root }
	t.Cleanup(func() { defaultProjectRootDir = old })
}

func createProjectTestLead(t *testing.T, e *Engine) protocol.Bot {
	t.Helper()
	lead, err := e.createLead(protocol.ExternalAgent{ID: "claude-code", Name: "Claude Code"})
	if err != nil {
		t.Fatalf("创建 Lead 失败: %v", err)
	}
	return lead
}

func TestCreateProjectAutoCreatesDefaultDir(t *testing.T) {
	e, _ := newAuditEngine(t)
	home := t.TempDir()
	t.Setenv("HOME", home)
	root := filepath.Join(home, "Documents", "LuluBot")
	withDefaultProjectRoot(t, root)
	lead := createProjectTestLead(t, e)

	dir := "~/Documents/LuluBot/自动创建项目"
	res, err := e.createProject(createProjectParams{Name: "自动创建项目", Dir: &dir, LeadBotID: &lead.ID})
	if err != nil {
		t.Fatalf("默认目录下创建项目应成功: %v", err)
	}
	abs := filepath.Join(root, "自动创建项目")
	info, statErr := os.Stat(abs)
	if statErr != nil || !info.IsDir() {
		t.Fatalf("默认目录未自动创建: %v", statErr)
	}
	wantReal, _ := filepath.EvalSymlinks(abs)
	if res.Project.Dir == nil || *res.Project.Dir != wantReal {
		t.Fatalf("项目目录不符，期望 %q，实际 %v", wantReal, res.Project.Dir)
	}
}

func TestCreateProjectReusesExistingDefaultDir(t *testing.T) {
	e, _ := newAuditEngine(t)
	root := filepath.Join(t.TempDir(), "LuluBot")
	withDefaultProjectRoot(t, root)
	lead := createProjectTestLead(t, e)

	existing := filepath.Join(root, "已有项目")
	if err := os.MkdirAll(existing, 0o755); err != nil {
		t.Fatalf("准备已有目录失败: %v", err)
	}
	marker := filepath.Join(existing, "keep.txt")
	if err := os.WriteFile(marker, []byte("keep"), 0o644); err != nil {
		t.Fatalf("准备文件失败: %v", err)
	}
	dir := existing
	res, err := e.createProject(createProjectParams{Name: "已有项目", Dir: &dir, LeadBotID: &lead.ID})
	if err != nil {
		t.Fatalf("复用已有目录应成功: %v", err)
	}
	wantReal, evalErr := filepath.EvalSymlinks(existing)
	if evalErr != nil {
		t.Fatalf("解析已有目录失败: %v", evalErr)
	}
	if res.Project.Dir == nil || *res.Project.Dir != wantReal {
		t.Fatalf("项目目录不符，期望 %q，实际 %v", wantReal, res.Project.Dir)
	}
	if _, err := os.Stat(marker); err != nil {
		t.Fatalf("已有目录内容不应被破坏: %v", err)
	}
}

func TestCreateProjectRejectsFileAtDefaultDir(t *testing.T) {
	e, _ := newAuditEngine(t)
	root := filepath.Join(t.TempDir(), "LuluBot")
	withDefaultProjectRoot(t, root)
	lead := createProjectTestLead(t, e)

	if err := os.MkdirAll(root, 0o755); err != nil {
		t.Fatalf("准备根目录失败: %v", err)
	}
	filePath := filepath.Join(root, "普通文件")
	if err := os.WriteFile(filePath, []byte("x"), 0o644); err != nil {
		t.Fatalf("准备普通文件失败: %v", err)
	}
	dir := filePath
	_, err := e.createProject(createProjectParams{Name: "普通文件", Dir: &dir, LeadBotID: &lead.ID})
	if err == nil || !strings.Contains(err.Error(), "项目目录不是有效目录") {
		t.Fatalf("默认目录下是普通文件时应报无效目录: %v", err)
	}
}

func TestCreateProjectBlocksDefaultDirSymlinkIntoManagedRoot(t *testing.T) {
	e, _ := newAuditEngine(t)
	root := filepath.Join(t.TempDir(), "LuluBot")
	withDefaultProjectRoot(t, root)
	lead := createProjectTestLead(t, e)

	if err := os.MkdirAll(root, 0o755); err != nil {
		t.Fatalf("准备根目录失败: %v", err)
	}
	if err := os.Symlink(e.store.RootDir(), filepath.Join(root, "escape")); err != nil {
		t.Fatalf("创建软链失败: %v", err)
	}
	dir := filepath.Join(root, "escape", "nested", "proj")
	_, err := e.createProject(createProjectParams{Name: "托管目录", Dir: &dir, LeadBotID: &lead.ID})
	if err == nil || !strings.Contains(err.Error(), "项目目录不能位于 LuluBot 托管数据目录内") {
		t.Fatalf("软链指向托管目录时应拦截: %v", err)
	}
	if _, statErr := os.Stat(filepath.Join(e.store.RootDir(), "nested")); !os.IsNotExist(statErr) {
		t.Fatalf("拦截前不应在托管目录内创建任何目录: %v", statErr)
	}
}

func TestCreateProjectRejectsDefaultRootItself(t *testing.T) {
	e, _ := newAuditEngine(t)
	root := filepath.Join(t.TempDir(), "LuluBot")
	withDefaultProjectRoot(t, root)
	lead := createProjectTestLead(t, e)

	dir := root
	_, err := e.createProject(createProjectParams{Name: "根目录", Dir: &dir, LeadBotID: &lead.ID})
	if err == nil || !strings.Contains(err.Error(), "项目目录不存在") {
		t.Fatalf("直接传默认根目录本身不应自动创建: %v", err)
	}
	if _, statErr := os.Stat(root); !os.IsNotExist(statErr) {
		t.Fatalf("不应创建默认根目录本身: %v", statErr)
	}
}

func TestCreateProjectRejectsMissingNonDefaultDir(t *testing.T) {
	e, _ := newAuditEngine(t)
	root := filepath.Join(t.TempDir(), "LuluBot")
	withDefaultProjectRoot(t, root)
	lead := createProjectTestLead(t, e)

	dir := filepath.Join(t.TempDir(), "not-exist")
	_, err := e.createProject(createProjectParams{Name: "非默认", Dir: &dir, LeadBotID: &lead.ID})
	if err == nil || !strings.Contains(err.Error(), "项目目录不存在") {
		t.Fatalf("非默认根目录下不存在路径应报错: %v", err)
	}
	if _, statErr := os.Stat(dir); !os.IsNotExist(statErr) {
		t.Fatalf("非默认目录不应被自动创建: %v", statErr)
	}
}
