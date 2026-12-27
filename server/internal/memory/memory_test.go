package memory

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

func writeMockAIMemory(t *testing.T, dir string) (scriptPath, logPath string) {
	t.Helper()
	logPath = filepath.Join(dir, "invocations.log")
	scriptPath = filepath.Join(dir, "ai-memory")
	script := `#!/bin/sh
set -e
printf 'HOME=%s|ARGS=%s\n' "$HOME" "$*" >> "` + logPath + `"
cmd="$1"
shift
case "$cmd" in
  list)
    ns=""
    for arg in "$@"; do
      case "$arg" in
        --namespace=*) ns="${arg#--namespace=}" ;;
      esac
    done
    if [ "$ns" = "bot-worker" ]; then
      printf '{"memories":[{"id":"m-1","namespace":"bot-worker","title":"发布流程","content":"先跑单元测试再发布","tags":["ci","release"],"updated_at":"2026-12-10T10:00:00Z"},{"id":"m-2","namespace":"bot-worker","title":"旧记录","content":"发布脚本已更新","tags":["ops"],"updated_at":"2026-12-11T10:00:00Z"}]}'
    elif [ "$ns" = "shared" ]; then
      printf '{"memories":[{"id":"m-s1","namespace":"shared","title":"仓库地址","content":"统一位于 workspaces，发布前要检查分支","tags":["shared"],"updated_at":"2026-12-12T10:00:00Z"}]}'
    else
      printf '{"memories":[{"id":"m-1","namespace":"bot-worker","title":"发布流程","content":"先跑单元测试","tags":["ci"],"updated_at":"2026-12-10T10:00:00Z"},{"id":"m-s1","namespace":"shared","title":"仓库地址","content":"统一位于 workspaces","tags":["shared"],"updated_at":"2026-12-12T10:00:00Z"},{"id":"m-other","namespace":"bot-other","title":"其他笔记","content":"私有内容","tags":[],"updated_at":"2026-12-13T10:00:00Z"}]}'
    fi
    ;;
  get)
    id="$1"
    case "$id" in
      m-1)
        printf '{"memory":{"id":"m-1","namespace":"bot-worker","title":"发布流程","content":"先跑单元测试","tags":["ci"],"updated_at":"2026-12-10T10:00:00Z"}}'
        ;;
      m-s1)
        printf '{"memory":{"id":"m-s1","namespace":"shared","title":"仓库地址","content":"统一位于 workspaces","tags":["shared"],"updated_at":"2026-12-12T10:00:00Z"}}'
        ;;
      m-other)
        printf '{"memory":{"id":"m-other","namespace":"bot-other","title":"其他笔记","content":"私有内容","tags":[],"updated_at":"2026-12-13T10:00:00Z"}}'
        ;;
      *)
        echo "not found" >&2
        exit 1
        ;;
    esac
    ;;
  store)
    ns=""
    title=""
    content=""
    for arg in "$@"; do
      case "$arg" in
        --namespace=*) ns="${arg#--namespace=}" ;;
        --title=*) title="${arg#--title=}" ;;
        --content=*) content="${arg#--content=}" ;;
      esac
    done
    printf '{"id":"m-new","namespace":"%s","title":"%s","content":"%s","tags":["t1"],"created_at":"2026-12-15T00:00:00Z"}' "$ns" "$title" "$content"
    ;;
  update)
    id="$1"
    printf '{"id":"%s","namespace":"bot-worker","title":"更新后","content":"新内容","tags":["v2"],"updated_at":"2026-12-15T01:00:00Z"}' "$id"
    ;;
  delete)
    printf '{"ok":true}'
    ;;
  *)
    echo "unknown command: $cmd" >&2
    exit 1
    ;;
esac
`
	if err := os.WriteFile(scriptPath, []byte(script), 0o755); err != nil {
		t.Fatalf("写入 mock ai-memory 失败: %v", err)
	}
	return scriptPath, logPath
}

func TestClientCLIIsolationAndCommands(t *testing.T) {
	tmp := t.TempDir()
	scriptPath, logPath := writeMockAIMemory(t, tmp)
	loc := DefaultLocation(tmp)
	client := NewClient(scriptPath, loc)

	worker := protocol.Bot{ID: "w1", Name: "Worker", MemoryNamespace: "bot-worker", IsLead: false}
	lead := protocol.Bot{ID: "l1", Name: "Lead", MemoryNamespace: "bot-lead", IsLead: true}

	ctx := context.Background()

	// 验证 Save：支持以 "-" 开头的内容并检查环境变量 HOME 与 --db 参数
	saved, err := client.Save(ctx, worker, "-带横线标题", "-带横线内容", []string{"tag1", "tag2"}, "")
	if err != nil {
		t.Fatalf("Save 失败: %v", err)
	}
	if saved.ID != "m-new" || saved.Namespace != "bot-worker" || saved.Title != "-带横线标题" {
		t.Fatalf("Save 返回意外结果: %+v", saved)
	}

	// 验证 Search：跨 own + shared 检索并按命中数 + updatedAt 排序
	found, err := client.Search(ctx, worker, "发布 单元测试", "", 10)
	if err != nil {
		t.Fatalf("Search 失败: %v", err)
	}
	if len(found) != 3 {
		t.Fatalf("期望命中 3 条记录，实际 %d: %+v", len(found), found)
	}
	// m-1 同时命中“发布”与“单元测试”（2 分），排在最前
	if found[0].ID != "m-1" {
		t.Fatalf("期望 m-1 排第一，实际 %s", found[0].ID)
	}
	// m-s1 与 m-2 同为 1 分，m-s1 更新时间更晚应排在 m-2 之前
	if found[1].ID != "m-s1" || found[2].ID != "m-2" {
		t.Fatalf("同分排序不符预期: %+v", found)
	}

	// 验证 Update 与 Delete（自己的记忆）
	newTitle := "更新后"
	updated, err := client.Update(ctx, worker, "m-1", &newTitle, nil, nil)
	if err != nil {
		t.Fatalf("Update 失败: %v", err)
	}
	if updated.Title != "更新后" {
		t.Fatalf("Update 结果异常: %+v", updated)
	}
	if err := client.Delete(ctx, worker, "m-1"); err != nil {
		t.Fatalf("Delete 失败: %v", err)
	}

	// 验证 Lead 可以列出 all 并写入 shared
	allItems, err := client.List(ctx, lead, AllNamespaces, 20)
	if err != nil {
		t.Fatalf("Lead List(all) 失败: %v", err)
	}
	if len(allItems) != 3 {
		t.Fatalf("期望列出 3 条全量记忆，实际 %d", len(allItems))
	}
	sharedRec, err := client.Save(ctx, lead, "共享规则", "所有 Bot 遵循", nil, SharedNamespace)
	if err != nil {
		t.Fatalf("Lead 写 shared 失败: %v", err)
	}
	if sharedRec.Namespace != SharedNamespace {
		t.Fatalf("期望写入 shared，实际 %s", sharedRec.Namespace)
	}

	// 检查 mock 日志：HOME 必须隔离为 loc.Home，参数必须含 --db=loc.Database 与 --json
	logData, err := os.ReadFile(logPath)
	if err != nil {
		t.Fatalf("读取调用日志失败: %v", err)
	}
	lines := strings.Split(strings.TrimSpace(string(logData)), "\n")
	if len(lines) == 0 {
		t.Fatal("未记录任何 ai-memory 调用")
	}
	expectedHome := "HOME=" + loc.Home + "|"
	expectedDB := "--db=" + loc.Database
	for _, line := range lines {
		if !strings.HasPrefix(line, expectedHome) {
			t.Errorf("HOME 未隔离，期望前缀 %q，实际：%s", expectedHome, line)
		}
		if !strings.Contains(line, expectedDB) || !strings.Contains(line, "--json") {
			t.Errorf("缺少 --db 或 --json 参数：%s", line)
		}
	}
	if !strings.Contains(lines[0], "--tier=long") || !strings.Contains(lines[0], "--agent-id=bot-worker") {
		t.Errorf("store 参数缺少 tier 或 agent-id：%s", lines[0])
	}
}

func TestClientPermissionBoundaries(t *testing.T) {
	tmp := t.TempDir()
	scriptPath, _ := writeMockAIMemory(t, tmp)
	client := NewClient(scriptPath, DefaultLocation(tmp))

	worker := protocol.Bot{ID: "w1", Name: "Worker", MemoryNamespace: "bot-worker", IsLead: false}
	lead := protocol.Bot{ID: "l1", Name: "Lead", MemoryNamespace: "bot-lead", IsLead: true}
	ctx := context.Background()

	// 普通 Bot 不能写 shared
	if _, err := client.Save(ctx, worker, "标题", "内容", nil, SharedNamespace); err == nil || !strings.Contains(err.Error(), "共享记忆只有 lead 能写") {
		t.Fatalf("普通 Bot 写 shared 应被拒绝，实际 err=%v", err)
	}
	// 普通 Bot 不能写其他 Bot
	if _, err := client.Save(ctx, worker, "标题", "内容", nil, "bot-other"); err == nil || !strings.Contains(err.Error(), "只能修改自己") {
		t.Fatalf("普通 Bot 写其他命名空间应被拒绝，实际 err=%v", err)
	}
	// 普通 Bot 不能更新 shared 里的记录
	title := "篡改"
	if _, err := client.Update(ctx, worker, "m-s1", &title, nil, nil); err == nil || !strings.Contains(err.Error(), "共享记忆只有 lead 能写") {
		t.Fatalf("普通 Bot 更新 shared 应被拒绝，实际 err=%v", err)
	}
	// 普通 Bot 不能删除其他 Bot 的记录
	if err := client.Delete(ctx, worker, "m-other"); err == nil || !strings.Contains(err.Error(), "只能修改自己") {
		t.Fatalf("普通 Bot 删除其他 Bot 记忆应被拒绝，实际 err=%v", err)
	}
	// 普通 Bot 不能列其他 Bot 或 all
	if _, err := client.List(ctx, worker, "bot-other", 10); err == nil {
		t.Fatal("普通 Bot 读取其他 Bot 命名空间应失败")
	}
	if _, err := client.List(ctx, worker, AllNamespaces, 10); err == nil || !strings.Contains(err.Error(), "只有 lead") {
		t.Fatalf("普通 Bot List(all) 应失败，实际 err=%v", err)
	}
	if _, err := client.Search(ctx, worker, "测试", AllNamespaces, 10); err == nil || !strings.Contains(err.Error(), "只有 lead") {
		t.Fatalf("普通 Bot Search(all) 应失败，实际 err=%v", err)
	}
	// 空搜索词报错
	if _, err := client.Search(ctx, worker, "   ", "", 10); err == nil || !strings.Contains(err.Error(), "缺少搜索词") {
		t.Fatalf("空搜索词应失败，实际 err=%v", err)
	}
	// 普通 Bot 可以读 shared
	sharedList, err := client.List(ctx, worker, SharedNamespace, 10)
	if err != nil || len(sharedList) != 1 {
		t.Fatalf("普通 Bot 应可读取 shared，err=%v len=%d", err, len(sharedList))
	}
	// Lead 可以更新和删除 shared 及其他 Bot 记录
	if _, err := client.Update(ctx, lead, "m-s1", &title, nil, nil); err != nil {
		t.Fatalf("Lead 更新 shared 应成功: %v", err)
	}
	if err := client.Delete(ctx, lead, "m-other"); err != nil {
		t.Fatalf("Lead 删除其他 Bot 记忆应成功: %v", err)
	}
	// 不存在的 ID 返回找不到
	if err := client.Delete(ctx, lead, "non-existent"); err == nil || !strings.Contains(err.Error(), "找不到记忆") {
		t.Fatalf("删除不存在记录应报找不到，实际 err=%v", err)
	}
}

func TestIsValidID(t *testing.T) {
	if !IsValidID("abc-123-DEF") {
		t.Error("合法 UUID/ID 应通过校验")
	}
	for _, bad := range []string{"", "-abc", "--db=/tmp/x", "a b", "a/b"} {
		if IsValidID(bad) {
			t.Errorf("非法 ID %q 不应通过校验", bad)
		}
	}
}

func TestLocateBinary(t *testing.T) {
	tmp := t.TempDir()
	// 场景 1：.app 包内 Contents/Helpers/ai-memory
	appExe := filepath.Join(tmp, "LuluBot.app", "Contents", "MacOS", "lulubot")
	bundledMem := filepath.Join(tmp, "LuluBot.app", "Contents", "Helpers", "ai-memory")
	if err := os.MkdirAll(filepath.Dir(appExe), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Dir(bundledMem), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(bundledMem, []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	if got := LocateBinary(appExe); got != bundledMem {
		t.Fatalf("期望命中 .app Helpers 路径 %q，实际 %q", bundledMem, got)
	}

	// 场景 2：同目录 sibling binary
	binDir := filepath.Join(tmp, "bin")
	if err := os.MkdirAll(binDir, 0o755); err != nil {
		t.Fatal(err)
	}
	sibMem := filepath.Join(binDir, "ai-memory")
	if err := os.WriteFile(sibMem, []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	if got := LocateBinary(filepath.Join(binDir, "lulubot")); got != sibMem {
		t.Fatalf("期望命中同目录 %q，实际 %q", sibMem, got)
	}
}

type fakeMemoryBackend struct {
	records map[string]Record
	deleted []string
}

func (f *fakeMemoryBackend) List(_ context.Context, namespace string, limit int) ([]Record, error) {
	out := make([]Record, 0, len(f.records))
	for _, r := range f.records {
		if namespace == "" || r.Namespace == namespace {
			out = append(out, r)
		}
	}
	if limit > 0 && len(out) > limit {
		out = out[:limit]
	}
	return out, nil
}

func (f *fakeMemoryBackend) Get(_ context.Context, id string) (*Record, error) {
	r, ok := f.records[id]
	if !ok {
		return nil, nil
	}
	return &r, nil
}

func (f *fakeMemoryBackend) Save(_ context.Context, namespace, title, content string, tags []string, _ string) (Record, error) {
	rec := Record{ID: "new", Namespace: namespace, Title: title, Content: content, Tags: tags}
	f.records[rec.ID] = rec
	return rec, nil
}

func (f *fakeMemoryBackend) Update(_ context.Context, id string, title, content *string, tags *[]string) (Record, error) {
	r := f.records[id]
	if title != nil {
		r.Title = *title
	}
	if content != nil {
		r.Content = *content
	}
	if tags != nil {
		r.Tags = *tags
	}
	f.records[id] = r
	return r, nil
}

func (f *fakeMemoryBackend) Delete(_ context.Context, id string) error {
	delete(f.records, id)
	f.deleted = append(f.deleted, id)
	return nil
}

func TestClearNamespaceOnlyDeletesTargetBotNamespace(t *testing.T) {
	backend := &fakeMemoryBackend{
		records: map[string]Record{
			"m-1": {ID: "m-1", Namespace: "bot-alpha", Title: "A1"},
			"m-2": {ID: "m-2", Namespace: "bot-alpha", Title: "A2"},
			"m-3": {ID: "m-3", Namespace: "bot-beta", Title: "B1"},
			"m-s": {ID: "m-s", Namespace: SharedNamespace, Title: "S1"},
		},
	}
	client := NewClientWithBackend(backend, Location{})
	ctx := context.Background()

	// shared 与 all 必须被拒绝清空
	if n, err := client.ClearNamespace(ctx, SharedNamespace); err != nil || n != 0 {
		t.Fatalf("ClearNamespace(shared) 应为空操作，got n=%d err=%v", n, err)
	}
	if n, err := client.ClearNamespace(ctx, AllNamespaces); err != nil || n != 0 {
		t.Fatalf("ClearNamespace(all) 应为空操作，got n=%d err=%v", n, err)
	}
	if len(backend.records) != 4 {
		t.Fatalf("保护命名空间不应删除任何记忆，剩余=%d", len(backend.records))
	}

	// 只清空 bot-alpha，保留 bot-beta 与 shared
	n, err := client.ClearNamespace(ctx, "bot-alpha")
	if err != nil || n != 2 {
		t.Fatalf("ClearNamespace(bot-alpha) 期望删除 2 条，got n=%d err=%v", n, err)
	}
	if _, exists := backend.records["m-1"]; exists {
		t.Fatal("m-1 应已删除")
	}
	if _, exists := backend.records["m-2"]; exists {
		t.Fatal("m-2 应已删除")
	}
	if _, exists := backend.records["m-3"]; !exists {
		t.Fatal("bot-beta 的记忆不应被删除")
	}
	if _, exists := backend.records["m-s"]; !exists {
		t.Fatal("shared 的记忆不应被删除")
	}
}

func TestClientProjectMemoryPermissions(t *testing.T) {
	backend := &fakeMemoryBackend{
		records: map[string]Record{
			"m-p1": {ID: "m-p1", Namespace: "project-prj-1", Title: "项目一架构拍板", Content: "统一走项目级记忆"},
			"m-p2": {ID: "m-p2", Namespace: "project-prj-2", Title: "项目二机密", Content: "不得越权读取"},
			"m-p3": {ID: "m-p3", Namespace: "project-prj-3", Title: "归档中项目记录", Content: "只读"},
			"m-p4": {ID: "m-p4", Namespace: "project-prj-4", Title: "已归档项目记录", Content: "只读"},
			"m-w":  {ID: "m-w", Namespace: "bot-worker", Title: "个人习惯", Content: "使用中文注释"},
			"m-s":  {ID: "m-s", Namespace: SharedNamespace, Title: "共享事实", Content: "长期有效"},
		},
	}
	type projectPerm struct {
		members map[string]bool
		active  bool
	}
	perms := map[string]projectPerm{
		"project-prj-1": {members: map[string]bool{"w1": true, "l1": true}, active: true},
		"project-prj-2": {members: map[string]bool{"w2": true}, active: true},
		"project-prj-3": {members: map[string]bool{"w1": true}, active: false},
		"project-prj-4": {members: map[string]bool{"w1": true, "l1": true}, active: false},
	}
	client := NewClientWithBackend(backend, Location{})
	client.SetProjectAccess(func(caller protocol.Bot, namespace string) (bool, bool) {
		perm, ok := perms[namespace]
		if !ok {
			return false, false
		}
		if !caller.IsLead && !perm.members[caller.ID] {
			return false, false
		}
		return true, perm.active
	})
	ctx := context.Background()

	worker := protocol.Bot{ID: "w1", Name: "Worker", MemoryNamespace: "bot-worker"}
	projectLead := protocol.Bot{ID: "l1", Name: "ProjectLead", MemoryNamespace: "bot-lead"}
	globalLead := protocol.Bot{ID: "g1", Name: "GlobalLead", MemoryNamespace: "bot-global-lead", IsLead: true}
	title := "改写"

	// 非项目默认搜索不包含项目记忆
	found, err := client.Search(ctx, worker, "架构拍板", "", 10)
	if err != nil || len(found) != 0 {
		t.Fatalf("默认搜索不应包含项目记忆: found=%+v err=%v", found, err)
	}
	// 项目话题默认搜索携带项目命名空间时命中
	found, err = client.SearchWithDefaultScopes(ctx, worker, "架构拍板", "project-prj-1", 10)
	if err != nil || len(found) != 1 || found[0].ID != "m-p1" {
		t.Fatalf("项目默认搜索应命中本项目记忆: found=%+v err=%v", found, err)
	}
	// 非成员携带项目命名空间时自动忽略该范围
	found, err = client.SearchWithDefaultScopes(ctx, worker, "机密", "project-prj-2", 10)
	if err != nil || len(found) != 0 {
		t.Fatalf("非项目成员不应搜到其他项目记忆: found=%+v err=%v", found, err)
	}

	// 活跃项目普通成员可读写本项目记忆
	if items, err := client.List(ctx, worker, "project-prj-1", 10); err != nil || len(items) != 1 {
		t.Fatalf("活跃项目成员应可读取本项目记忆: items=%+v err=%v", items, err)
	}
	if rec, err := client.Save(ctx, worker, "决策", "采用方案 A", []string{"架构"}, "project-prj-1"); err != nil || rec.Namespace != "project-prj-1" {
		t.Fatalf("活跃项目普通成员应可写入本项目记忆: rec=%+v err=%v", rec, err)
	}
	if _, err := client.Update(ctx, worker, "m-p1", &title, nil, nil); err != nil {
		t.Fatalf("活跃项目普通成员应可更新本项目记忆: %v", err)
	}
	if _, err := client.Save(ctx, worker, "个人", "内容", nil, ""); err != nil || backend.records["new"].Namespace != "bot-worker" {
		t.Fatalf("成员默认保存应写自己的命名空间: %v", err)
	}

	// 活跃项目成员不能写 shared 或他人空间
	if _, err := client.Save(ctx, worker, "标题", "内容", nil, SharedNamespace); err == nil || !strings.Contains(err.Error(), "共享记忆只有 lead 能写") {
		t.Fatalf("普通成员写 shared 应被拒绝: %v", err)
	}
	if _, err := client.Save(ctx, worker, "标题", "内容", nil, "bot-other"); err == nil || !strings.Contains(err.Error(), "只能修改自己") {
		t.Fatalf("普通成员写他人命名空间应被拒绝: %v", err)
	}
	// 跨项目越权读写必须拒绝
	if _, err := client.List(ctx, worker, "project-prj-2", 10); err == nil {
		t.Fatal("跨项目读取应被拒绝")
	}
	if _, err := client.Search(ctx, worker, "机密", "project-prj-2", 10); err == nil {
		t.Fatal("跨项目搜索应被拒绝")
	}
	if _, err := client.Save(ctx, worker, "标题", "内容", nil, "project-prj-2"); err == nil {
		t.Fatal("跨项目写入应被拒绝")
	}
	if err := client.Delete(ctx, worker, "m-p2"); err == nil {
		t.Fatal("跨项目删除应被拒绝")
	}
	// 不存在的项目命名空间一律拒绝
	if _, err := client.List(ctx, globalLead, "project-prj-missing", 10); err == nil {
		t.Fatal("不存在的项目命名空间应拒绝读取")
	}
	if _, err := client.Save(ctx, globalLead, "标题", "内容", nil, "project-prj-missing"); err == nil {
		t.Fatal("不存在的项目命名空间应拒绝写入")
	}

	// 归档中项目只读：成员与全局 Lead 均可读不可写
	for _, tc := range []struct {
		bot protocol.Bot
		ns  string
		id  string
	}{
		{worker, "project-prj-3", "m-p3"},
		{globalLead, "project-prj-4", "m-p4"},
		{projectLead, "project-prj-4", "m-p4"},
	} {
		if items, err := client.List(ctx, tc.bot, tc.ns, 10); err != nil || len(items) == 0 {
			t.Fatalf("归档项目应可读: bot=%s ns=%s items=%+v err=%v", tc.bot.ID, tc.ns, items, err)
		}
		if _, err := client.Save(ctx, tc.bot, "标题", "内容", nil, tc.ns); err == nil || !strings.Contains(err.Error(), "项目记忆只读") {
			t.Fatalf("归档项目应禁止写入: bot=%s ns=%s err=%v", tc.bot.ID, tc.ns, err)
		}
		if _, err := client.Update(ctx, tc.bot, tc.id, &title, nil, nil); err == nil || !strings.Contains(err.Error(), "项目记忆只读") {
			t.Fatalf("归档项目按记录 ID 更新应被拒绝: bot=%s id=%s err=%v", tc.bot.ID, tc.id, err)
		}
		if err := client.Delete(ctx, tc.bot, tc.id); err == nil || !strings.Contains(err.Error(), "项目记忆只读") {
			t.Fatalf("归档项目按记录 ID 删除应被拒绝: bot=%s id=%s err=%v", tc.bot.ID, tc.id, err)
		}
	}
	// 全局 Lead 在归档项目下仍可读写自己与 shared
	if _, err := client.Save(ctx, globalLead, "个人", "内容", nil, ""); err != nil || backend.records["new"].Namespace != "bot-global-lead" {
		t.Fatalf("全局 Lead 写自己记忆应正常: %v", err)
	}
	if _, err := client.Save(ctx, globalLead, "共享", "内容", nil, SharedNamespace); err != nil || backend.records["new"].Namespace != SharedNamespace {
		t.Fatalf("全局 Lead 写 shared 应正常: %v", err)
	}
	// 全局 Lead 在活跃项目可写
	if _, err := client.Save(ctx, globalLead, "总管决策", "内容", nil, "project-prj-1"); err != nil || backend.records["new"].Namespace != "project-prj-1" {
		t.Fatalf("全局 Lead 写活跃项目记忆应正常: %v", err)
	}
	// 活跃项目成员可删除本项目记录
	if err := client.Delete(ctx, worker, "m-p1"); err != nil {
		t.Fatalf("活跃项目成员删除本项目记忆应成功: %v", err)
	}

	// ClearNamespace 绝不清空任何项目记忆命名空间
	before := len(backend.records)
	if n, err := client.ClearNamespace(ctx, "project-prj-1"); err != nil || n != 0 {
		t.Fatalf("ClearNamespace(project-*) 应为空操作: n=%d err=%v", n, err)
	}
	if len(backend.records) != before {
		t.Fatalf("ClearNamespace 不应删除项目记忆: before=%d after=%d", before, len(backend.records))
	}

	// 默认搜索范围去重：自己的命名空间就是项目命名空间时不重复扫描且可正常搜索
	dupCaller := protocol.Bot{ID: "w1", Name: "Dup", MemoryNamespace: "project-prj-3"}
	if _, err := client.SearchWithDefaultScopes(ctx, dupCaller, "只读", "project-prj-3", 10); err != nil {
		t.Fatalf("同命名空间默认搜索失败: %v", err)
	}
}
