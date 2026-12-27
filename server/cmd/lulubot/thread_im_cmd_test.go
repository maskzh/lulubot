package main

import (
	"bytes"
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/maskzh/lulubot/server/internal/engine"
	"github.com/maskzh/lulubot/server/internal/im"
	"github.com/maskzh/lulubot/server/internal/protocol"
	rt "github.com/maskzh/lulubot/server/internal/runtime"
	"github.com/maskzh/lulubot/server/internal/secrets"
	"github.com/maskzh/lulubot/server/internal/store"
	"github.com/maskzh/lulubot/server/internal/transport"
)

type cliMockIMDriver struct{}

func (cliMockIMDriver) Kind() string { return im.ChannelKindFeishu }

func (cliMockIMDriver) Start(_ context.Context, onEvent func(im.DriverEvent), _ func(context.Context, im.CardActionEvent) *im.CardActionResponse) error {
	if onEvent != nil {
		onEvent(im.DriverEvent{Kind: im.DriverEventStateChanged, State: im.StateConnected("测试飞书助手")})
	}
	return nil
}

func (cliMockIMDriver) Stop(context.Context) error { return nil }
func (cliMockIMDriver) SendReply(context.Context, im.OutgoingMessage, im.ReplyTarget) error {
	return nil
}
func (cliMockIMDriver) SendCard(context.Context, protocol.BotSurface, im.ReplyTarget) (string, error) {
	return "om_mock", nil
}
func (cliMockIMDriver) UpdateCard(context.Context, string, protocol.BotSurface) error { return nil }
func (cliMockIMDriver) FinishReply(context.Context, im.ReplyTarget)                   {}

type cliMockIMFactory struct{}

func (cliMockIMFactory) MakeDriver(_ string, _ protocol.IMChannelConfig) (im.Driver, error) {
	return cliMockIMDriver{}, nil
}

func (cliMockIMFactory) TestConnection(_ context.Context, cfg protocol.IMChannelConfig) (protocol.IMTestResult, error) {
	if !im.IsFeishuConfigured(cfg.Feishu) {
		return protocol.IMTestResult{}, im.ErrInvalidConfiguration
	}
	name := "测试飞书助手"
	return protocol.IMTestResult{BotDisplayName: &name, Detail: "连接成功：" + name}, nil
}

type cliMacCall struct {
	action string
	botID  string
}

func startThreadCLITestServer(t *testing.T) (string, *[]cliMacCall) {
	t.Helper()
	root, err := os.MkdirTemp("", "lbc-*")
	if err != nil {
		t.Fatalf("创建短数据目录失败: %v", err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(root) })
	t.Setenv(store.HomeEnvName, root)
	fakeHC := filepath.Join(root, "fake-hc")
	if err := os.WriteFile(fakeHC, []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatalf("写入 fake-hc 失败: %v", err)
	}
	st := store.NewFileStore(root)
	if err := st.Bootstrap(); err != nil {
		t.Fatalf("Bootstrap 失败: %v", err)
	}
	now := time.Date(2026, 12, 27, 10, 0, 0, 0, time.UTC)
	lead := protocol.Bot{
		ID: "bot-1", Name: "Lulu", AgentID: "claude-code", WorkspacePath: filepath.Join(root, "bots", "lulu"),
		MemoryNamespace: "bot-lulu", CreatedAt: protocol.NewTimestamp(now), IsLead: true,
	}
	helper := protocol.Bot{
		ID: "bot-2", Name: "小助手", AgentID: "codex", WorkspacePath: filepath.Join(root, "bots", "helper"),
		MemoryNamespace: "bot-helper", CreatedAt: protocol.NewTimestamp(now),
	}
	for _, b := range []protocol.Bot{lead, helper} {
		if err := st.UpsertBot(b); err != nil {
			t.Fatalf("UpsertBot 失败: %v", err)
		}
	}
	projectID := "prj-demo"
	role := protocol.Bot{
		ID: "bot-3", Name: "项目角色A", AgentID: "claude-code", WorkspacePath: filepath.Join(root, "bots", "role"),
		MemoryNamespace: "bot-role", CreatedAt: protocol.NewTimestamp(now), ProjectID: &projectID,
	}
	if err := st.UpsertBot(role); err != nil {
		t.Fatalf("UpsertBot 项目角色失败: %v", err)
	}
	if err := st.UpsertProject(protocol.Project{
		ID: projectID, Name: "演示项目", LeadBotID: lead.ID, MemberBotIDs: []string{helper.ID},
		Status: protocol.ProjectStatusActive, CreatedAt: protocol.NewTimestamp(now),
	}); err != nil {
		t.Fatalf("UpsertProject 失败: %v", err)
	}
	macCalls := &[]cliMacCall{}
	herdr := rt.NewHerdrRuntime(rt.HerdrOptions{Runner: &cliFakeRunner{}, BundledHCPath: fakeHC, SessionName: "thread-cli-test"})
	eng := engine.New(st, engine.Options{
		Build: "thread-cli-test", HomeDirectory: root, Runtime: herdr,
		DisableEventFollower: true, DisableScheduleLoop: true,
		IMManager:            im.NewManager(cliMockIMFactory{}),
		Secrets:              secrets.New(secrets.NewMemoryStore(nil), nil),
		AgentInstalledLookup: func(string) bool { return true },
		MacInvoker: func(_ context.Context, req protocol.SystemActionRequest) (protocol.SystemActionResponse, error) {
			*macCalls = append(*macCalls, cliMacCall{action: req.Action, botID: strPtrValue(req.BotID)})
			return protocol.SystemActionResponse{ID: req.ID, OK: true, Output: "opened"}, nil
		},
	})
	if err := eng.Start(); err != nil {
		t.Fatalf("Engine Start 失败: %v", err)
	}
	t.Cleanup(eng.Stop)
	srv := transport.NewServer(transport.ServerConfig{SocketPath: filepath.Join(st.RunDir(), socketFileName), Build: "thread-cli-test", Handler: eng})
	if err := srv.Start(); err != nil {
		t.Fatalf("Server Start 失败: %v", err)
	}
	t.Cleanup(srv.Close)
	return root, macCalls
}

func strPtrValue(v *string) string {
	if v == nil {
		return ""
	}
	return *v
}

func runThreadCLI(t *testing.T, args ...string) (int, string, string) {
	t.Helper()
	var out, errBuf bytes.Buffer
	code := runWithIO(args, strings.NewReader(""), &out, &errBuf)
	return code, out.String(), errBuf.String()
}

func mustThreadCLI(t *testing.T, args ...string) string {
	t.Helper()
	code, out, errOut := runThreadCLI(t, args...)
	if code != exitCodeOK {
		t.Fatalf("%v 失败 code=%d stdout=%s stderr=%s", args, code, out, errOut)
	}
	return out
}

func findThreadByTitle(t *testing.T, title string) protocol.Thread {
	t.Helper()
	snap, err := fetchSnapshot("")
	if err != nil {
		t.Fatalf("fetchSnapshot 失败: %v", err)
	}
	for _, th := range snap.Threads {
		if th.Title == title {
			return th
		}
	}
	t.Fatalf("未找到话题「%s」: %+v", title, snap.Threads)
	return protocol.Thread{}
}

func TestCLIThreadSendProjectAndMisc(t *testing.T) {
	_, macCalls := startThreadCLITestServer(t)

	// 1. thread list / create / rename / close
	if out := mustThreadCLI(t, "thread", "list"); !strings.Contains(out, "Lulu") || !strings.Contains(out, "小助手") {
		t.Fatalf("thread list 输出不符: %q", out)
	}
	if out := mustThreadCLI(t, "thread", "create", "小助手", "--title", "发布讨论"); !strings.Contains(out, "已创建话题「发布讨论」") {
		t.Fatalf("thread create 输出不符: %q", out)
	}
	if out := mustThreadCLI(t, "thread", "create", "小助手", "--title", "项目话题", "--project", "演示项目"); !strings.Contains(out, "已创建话题「项目话题」") {
		t.Fatalf("thread create 项目话题输出不符: %q", out)
	}
	dir := t.TempDir()
	if out := mustThreadCLI(t, "thread", "create", "Lulu", "--title", "目录话题", "--target-dir", dir); !strings.Contains(out, "已创建话题「目录话题」") {
		t.Fatalf("thread create target-dir 输出不符: %q", out)
	}

	releaseThread := findThreadByTitle(t, "发布讨论")
	projectThread := findThreadByTitle(t, "项目话题")
	if projectThread.ProjectID == nil || *projectThread.ProjectID != "prj-demo" {
		t.Fatalf("项目话题应绑定项目: %+v", projectThread)
	}
	if out := mustThreadCLI(t, "thread", "list", "小助手"); !strings.Contains(out, releaseThread.ID) || !strings.Contains(out, projectThread.ID) || strings.Contains(out, "目录话题") {
		t.Fatalf("thread list 按 Bot 过滤不符: %q", out)
	}
	if out := mustThreadCLI(t, "thread", "list", "--project", "演示项目"); !strings.Contains(out, projectThread.ID) || !strings.Contains(out, "Project=演示项目") || strings.Contains(out, releaseThread.ID) {
		t.Fatalf("thread list 按项目过滤不符: %q", out)
	}
	// 支持唯一 ID 前缀与唯一标题
	mustThreadCLI(t, "thread", "rename", releaseThread.ID[:8], "发布复盘")
	if got := findThreadByTitle(t, "发布复盘"); got.ID != releaseThread.ID {
		t.Fatalf("按前缀重命名未生效: %+v", got)
	}
	mustThreadCLI(t, "thread", "rename", "发布复盘", "发布复盘2")
	if got := findThreadByTitle(t, "发布复盘2"); got.ID != releaseThread.ID {
		t.Fatalf("按标题重命名未生效: %+v", got)
	}
	// 同名话题应有歧义报错并提示完整 ID
	mustThreadCLI(t, "thread", "create", "小助手", "--title", "同名话题")
	mustThreadCLI(t, "thread", "create", "小助手", "--title", "同名话题")
	if code, _, errOut := runThreadCLI(t, "thread", "rename", "同名话题", "新名"); code == exitCodeOK || !strings.Contains(errOut, "完整 ID") {
		t.Fatalf("同名话题应报歧义错误: code=%d err=%s", code, errOut)
	}

	// 2. send --thread 两种写法与兼容写法
	if out := mustThreadCLI(t, "send", "--thread", "发布复盘2", "查看", "进展"); !strings.Contains(out, releaseThread.ID) {
		t.Fatalf("send --thread 输出不符: %q", out)
	}
	if out := mustThreadCLI(t, "send", "小助手", "--thread", projectThread.ID, "项目里同步一下"); !strings.Contains(out, projectThread.ID) {
		t.Fatalf("send <Bot> --thread 输出不符: %q", out)
	}
	if out := mustThreadCLI(t, "send", "Lulu", "普通消息"); !strings.Contains(out, "已发送给 Lulu") {
		t.Fatalf("send 兼容输出不符: %q", out)
	}
	snap, err := fetchSnapshot("")
	if err != nil {
		t.Fatalf("fetchSnapshot 失败: %v", err)
	}
	foundThreadMsg := false
	for _, tk := range snap.Tasks {
		if tk.ThreadID == releaseThread.ID && strings.Contains(tk.Prompt, "查看 进展") {
			foundThreadMsg = true
		}
	}
	if !foundThreadMsg {
		t.Fatalf("send --thread 未投递到目标话题: %+v", snap.Tasks)
	}

	// 3. project show 输出成员角色与开放话题
	out := mustThreadCLI(t, "project", "show", "演示项目")
	for _, want := range []string{"prj-demo", "[Lead] Lulu（bot-1）", "[项目角色] 项目角色A（bot-3）", "[受邀成员] 小助手（bot-2）", "开放话题：", projectThread.ID, "项目话题"} {
		if !strings.Contains(out, want) {
			t.Fatalf("project show 缺少 %q:\n%s", want, out)
		}
	}
	if strings.Contains(out, releaseThread.ID) {
		t.Fatalf("project show 不应包含非项目话题: %s", out)
	}

	// 4. thread close 支持标题匹配
	if out := mustThreadCLI(t, "thread", "close", "发布复盘2"); !strings.Contains(out, "已关闭话题「发布复盘2」") {
		t.Fatalf("thread close 输出不符: %q", out)
	}
	if out := mustThreadCLI(t, "thread", "list", "小助手"); strings.Contains(out, releaseThread.ID) {
		t.Fatalf("已关闭话题不应出现在开放列表: %q", out)
	}

	// 5. bot refresh-usage 与 chat open-rex（Bot / 话题）
	if out := mustThreadCLI(t, "bot", "refresh-usage", "Lulu"); !strings.Contains(out, "已刷新 Bot「Lulu」") {
		t.Fatalf("bot refresh-usage 输出不符: %q", out)
	}
	if out := mustThreadCLI(t, "chat", "open-rex", "Lulu"); !strings.Contains(out, "已在 Rex 中打开「Lulu」") {
		t.Fatalf("chat open-rex Bot 输出不符: %q", out)
	}
	if out := mustThreadCLI(t, "chat", "open-rex", projectThread.ID); !strings.Contains(out, "已在 Rex 中打开「小助手」") {
		t.Fatalf("chat open-rex 话题输出不符: %q", out)
	}
	if len(*macCalls) < 2 || (*macCalls)[0].botID != "bot-1" || (*macCalls)[1].botID != "bot-2" || (*macCalls)[0].action != rt.OpenInRexAction {
		t.Fatalf("chat open-rex 未调用 Mac 打开: %+v", *macCalls)
	}
}

func TestCLIBotIM(t *testing.T) {
	startThreadCLITestServer(t)

	// 新建渠道（整份提交），并验证 show 不回显密钥明文
	if out := mustThreadCLI(t, "bot", "im", "set", "小助手", "--platform", "feishu", "--app-id", "cli_app", "--app-secret", "sec_super_secret"); !strings.Contains(out, "已更新 Bot「小助手」的 IM 渠道 feishu") {
		t.Fatalf("bot im set 输出不符: %q", out)
	}
	out := mustThreadCLI(t, "bot", "im", "show", "小助手")
	for _, want := range []string{"渠道：feishu（feishu）", "状态：启用", "飞书 App ID：cli_app", "飞书 App Secret：已配置", "飞书域名：feishu"} {
		if !strings.Contains(out, want) {
			t.Fatalf("bot im show 缺少 %q:\n%s", want, out)
		}
	}
	if strings.Contains(out, "sec_super_secret") {
		t.Fatalf("bot im show 不应输出密钥明文: %s", out)
	}

	// 局部更新保留未传字段（app-id / app-secret 不丢）
	mustThreadCLI(t, "bot", "im", "set", "小助手", "--domain", "lark", "--disable", "--hide-in-desktop", "--ignore-images")
	snap, err := fetchSnapshot("")
	if err != nil {
		t.Fatalf("fetchSnapshot 失败: %v", err)
	}
	var configured protocol.Bot
	for _, b := range snap.Bots {
		if b.ID == "bot-2" {
			configured = b
		}
	}
	if len(configured.IMChannels) != 1 {
		t.Fatalf("IM 渠道数量不符: %+v", configured.IMChannels)
	}
	ch := configured.IMChannels[0]
	if ch.Enabled || ch.Feishu == nil || ch.Feishu.AppID != "cli_app" || ch.Feishu.AppSecret != "sec_super_secret" || ch.Feishu.Domain != "lark" ||
		ch.Policy.ShowInDesktopTranscript || ch.Policy.ReceiveImages {
		t.Fatalf("IM 渠道局部更新未保留或未应用字段: %+v", ch)
	}

	// 连通性测试与移除
	if out := mustThreadCLI(t, "bot", "im", "test", "小助手"); !strings.Contains(out, "连接成功：测试飞书助手") {
		t.Fatalf("bot im test 输出不符: %q", out)
	}
	if out := mustThreadCLI(t, "bot", "im", "remove", "小助手"); !strings.Contains(out, "已移除 Bot「小助手」的 IM 渠道 feishu") {
		t.Fatalf("bot im remove 输出不符: %q", out)
	}
	if out := mustThreadCLI(t, "bot", "im", "show", "小助手"); !strings.Contains(out, "未配置 IM 渠道") {
		t.Fatalf("移除后 bot im show 输出不符: %q", out)
	}
	if code, _, _ := runThreadCLI(t, "bot", "im", "set", "小助手", "--app-id", "only-id"); code == exitCodeOK {
		t.Fatal("没有已有渠道且未传 --platform 应失败")
	}
	if code, _, _ := runThreadCLI(t, "bot", "im", "test", "小助手"); code == exitCodeOK {
		t.Fatal("未配置渠道时 bot im test 应失败")
	}
}
