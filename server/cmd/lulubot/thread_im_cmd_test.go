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
	args   map[string]string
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
	st := mustOpenTestStore(t, root)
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
		seedDefaultThreadForBot(t, st, b)
	}
	projectID := "prj-demo"
	role := protocol.Bot{
		ID: "bot-3", Name: "项目角色A", AgentID: "claude-code", WorkspacePath: filepath.Join(root, "bots", "role"),
		MemoryNamespace: "bot-role", CreatedAt: protocol.NewTimestamp(now), ProjectID: &projectID,
	}
	if err := st.UpsertBot(role); err != nil {
		t.Fatalf("UpsertBot 项目角色失败: %v", err)
	}
	seedDefaultThreadForBot(t, st, role)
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
			*macCalls = append(*macCalls, cliMacCall{action: req.Action, botID: strPtrValue(req.BotID), args: req.Arguments})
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
	if out := mustThreadCLI(t, "thread", "create", "小助手", "--title", "发布讨论"); !strings.Contains(out, "已创建会话「发布讨论」") {
		t.Fatalf("thread create 输出不符: %q", out)
	}
	if out := mustThreadCLI(t, "thread", "create", "小助手", "--title", "项目话题", "--project", "演示项目"); !strings.Contains(out, "已创建会话「项目话题」") {
		t.Fatalf("thread create 项目话题输出不符: %q", out)
	}
	dir := t.TempDir()
	if out := mustThreadCLI(t, "thread", "create", "Lulu", "--title", "目录话题", "--target-dir", dir); !strings.Contains(out, "已创建会话「目录话题」") {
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
	// 前缀与标题交叉命中同一输入时也应报歧义
	mustThreadCLI(t, "thread", "create", "小助手", "--title", "交叉基准")
	crossThread := findThreadByTitle(t, "交叉基准")
	mustThreadCLI(t, "thread", "create", "小助手", "--title", crossThread.ID[:8])
	if code, _, errOut := runThreadCLI(t, "thread", "rename", crossThread.ID[:8], "不应生效"); code == exitCodeOK || !strings.Contains(errOut, "完整 ID") {
		t.Fatalf("前缀与标题交叉命中应报歧义: code=%d err=%s", code, errOut)
	}
	if got := findThreadByTitle(t, "交叉基准"); got.ID != crossThread.ID {
		t.Fatalf("歧义输入不应重命名任何话题: %+v", got)
	}

	// 2. send 两种清晰写法与正文不扫描 --thread
	if out := mustThreadCLI(t, "send", "--thread", "发布复盘2", "查看", "进展"); !strings.Contains(out, releaseThread.ID) {
		t.Fatalf("send --thread 输出不符: %q", out)
	}
	if out := mustThreadCLI(t, "send", "--thread", projectThread.ID, "项目里同步一下"); !strings.Contains(out, projectThread.ID) {
		t.Fatalf("send --thread 项目话题输出不符: %q", out)
	}
	if out := mustThreadCLI(t, "send", "Lulu", "普通消息"); !strings.Contains(out, "已发送给 Lulu") {
		t.Fatalf("send 兼容输出不符: %q", out)
	}
	if out := mustThreadCLI(t, "send", "Lulu", "解释", "--thread", releaseThread.ID); !strings.Contains(out, "已发送给 Lulu") {
		t.Fatalf("send Bot 正文含 --thread 应发给 Bot 默认话题: %q", out)
	}
	if out := mustThreadCLI(t, "send", "Lulu", "--", "--thread", "B"); !strings.Contains(out, "已发送给 Lulu") {
		t.Fatalf("send Bot -- 未按正文处理: %q", out)
	}
	if out := mustThreadCLI(t, "send", "--thread", projectThread.ID, "--", "--thread", "B"); !strings.Contains(out, projectThread.ID) {
		t.Fatalf("send --thread -- 未按正文处理: %q", out)
	}
	if code, _, _ := runThreadCLI(t, "send", "--thread=", "文本"); code == exitCodeOK {
		t.Fatal("send --thread= 空值应报错")
	}
	if code, _, _ := runThreadCLI(t, "send", "--thread"); code == exitCodeOK {
		t.Fatal("send --thread 缺值应报错")
	}
	snap, err := fetchSnapshot("")
	if err != nil {
		t.Fatalf("fetchSnapshot 失败: %v", err)
	}
	hasTask := func(threadID, prompt string) bool {
		for _, tk := range snap.Tasks {
			if tk.ThreadID != threadID {
				continue
			}
			if strings.Contains(tk.Prompt, prompt) {
				return true
			}
			for _, fu := range tk.FollowUps {
				if strings.Contains(fu.Prompt, prompt) {
					return true
				}
			}
		}
		return false
	}
	if !hasTask(releaseThread.ID, "查看 进展") {
		t.Fatalf("send --thread 未投递到目标话题: %+v", snap.Tasks)
	}
	if !hasTask(projectThread.ID, "项目里同步一下") {
		t.Fatalf("send --thread 未投递到项目话题: %+v", snap.Tasks)
	}
	if !hasTask("bot-1", "解释 --thread "+releaseThread.ID) {
		t.Fatalf("Bot 正文含 --thread 不应改投话题: %+v", snap.Tasks)
	}
	if !hasTask("bot-1", "--thread B") || !hasTask(projectThread.ID, "--thread B") {
		t.Fatalf("-- 后的 --thread 应按正文原样投递: %+v", snap.Tasks)
	}

	// 3. project show 输出成员角色与开放话题
	out := mustThreadCLI(t, "project", "show", "演示项目")
	for _, want := range []string{"prj-demo", "[Lead] Lulu（bot-1）", "[项目角色] 项目角色A（bot-3）", "[受邀成员] 小助手（bot-2）", "开放会话：", projectThread.ID, "项目话题"} {
		if !strings.Contains(out, want) {
			t.Fatalf("project show 缺少 %q:\n%s", want, out)
		}
	}
	if strings.Contains(out, releaseThread.ID) {
		t.Fatalf("project show 不应包含非项目话题: %s", out)
	}

	// 4. thread close 支持标题匹配
	if out := mustThreadCLI(t, "thread", "close", "发布复盘2"); !strings.Contains(out, "已关闭会话「发布复盘2」") {
		t.Fatalf("thread close 输出不符: %q", out)
	}
	if out := mustThreadCLI(t, "thread", "list", "小助手"); strings.Contains(out, releaseThread.ID) {
		t.Fatalf("已关闭话题不应出现在开放列表: %q", out)
	}

	// 5. bot refresh-usage 与 chat open-rex（仅接受 Bot）
	if out := mustThreadCLI(t, "bot", "refresh-usage", "Lulu"); !strings.Contains(out, "已刷新 Bot「Lulu」") {
		t.Fatalf("bot refresh-usage 输出不符: %q", out)
	}
	if out := mustThreadCLI(t, "chat", "open-rex", "Lulu"); !strings.Contains(out, "已在 Rex 中打开「Lulu」") {
		t.Fatalf("chat open-rex Bot 输出不符: %q", out)
	}
	if code, _, _ := runThreadCLI(t, "chat", "open-rex", projectThread.ID); code == exitCodeOK {
		t.Fatal("chat open-rex 不应接受话题 ID")
	}
	if len(*macCalls) != 1 || (*macCalls)[0].botID != "bot-1" || (*macCalls)[0].action != rt.OpenInRexAction {
		t.Fatalf("chat open-rex 未调用 Mac 打开: %+v", *macCalls)
	}
	if _, ok := (*macCalls)[0].args[rt.OpenInRexThreadArg]; ok {
		t.Fatalf("未指定 --thread 时不应传 thread_id: %+v", *macCalls)
	}
	if out := mustThreadCLI(t, "chat", "open-rex", "小助手", "--thread", projectThread.ID); !strings.Contains(out, "已在 Rex 中打开「小助手」") {
		t.Fatalf("chat open-rex --thread 输出不符: %q", out)
	}
	if len(*macCalls) != 2 || (*macCalls)[1].botID != "bot-2" || (*macCalls)[1].args[rt.OpenInRexThreadArg] != projectThread.ID {
		t.Fatalf("chat open-rex --thread 未透传 thread_id: %+v", *macCalls)
	}

	// 6. CLI 同名项目解析必须报歧义且列出 ID，不能静默命中首项
	for i := 0; i < 2; i++ {
		if _, err := callRPC(protocol.MethodCreateProject, map[string]any{"name": "重名项目", "leadBotId": "bot-1"}); err != nil {
			t.Fatalf("创建重名项目失败: %v", err)
		}
	}
	if code, _, errOut := runThreadCLI(t, "thread", "list", "--project", "重名项目"); code == exitCodeOK || !strings.Contains(errOut, "匹配到多个项目") {
		t.Fatalf("同名项目应报歧义: code=%d err=%s", code, errOut)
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

	// 多余参数报错不得回显密钥明文
	code, out, errOut := runThreadCLI(t, "bot", "im", "set", "小助手", "--enabled", "false", "--app-secret", "sec_leak_marker")
	if code == exitCodeOK {
		t.Fatal("多余位置参数应报错")
	}
	if strings.Contains(out+errOut, "sec_leak_marker") || !strings.Contains(errOut, "存在多余参数") {
		t.Fatalf("多余参数报错泄漏密钥或提示不符: out=%q err=%q", out, errOut)
	}

	// 局部更新保留未传字段（app-id / app-secret 不丢）
	mustThreadCLI(t, "bot", "im", "set", "小助手", "--domain", "lark", "--enabled=false", "--show-in-desktop=false", "--receive-images=false")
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

	// 同平台多渠道歧义与 ID/平台冲突校验
	mustThreadCLI(t, "bot", "im", "set", "小助手", "--id", "ch-a", "--platform", "feishu", "--app-id", "app-a", "--app-secret", "sec-a")
	mustThreadCLI(t, "bot", "im", "set", "小助手", "--id", "ch-b", "--platform", "feishu", "--app-id", "app-b", "--app-secret", "sec-b")
	if code, _, errOut := runThreadCLI(t, "bot", "im", "set", "小助手", "--platform", "feishu", "--enabled=false"); code == exitCodeOK || !strings.Contains(errOut, "多条类型为「feishu」") {
		t.Fatalf("同平台多渠道未传 --id 应报歧义: code=%d err=%s", code, errOut)
	}
	if code, _, errOut := runThreadCLI(t, "bot", "im", "set", "小助手", "--id", "ch-a", "--platform", "lark", "--enabled=false"); code == exitCodeOK || !strings.Contains(errOut, "冲突") {
		t.Fatalf("--id 与 --platform 冲突应报错: code=%d err=%s", code, errOut)
	}
	mustThreadCLI(t, "bot", "im", "remove", "小助手", "--id", "ch-a")
	mustThreadCLI(t, "bot", "im", "remove", "小助手", "--id", "ch-b")

	// 省略 --id 自动生成的 ID 与已有其他类型渠道碰撞时拒绝覆盖，原配置与密钥完整保留
	mustThreadCLI(t, "bot", "im", "set", "小助手", "--platform", "feishu", "--id", "lark", "--app-id", "demo", "--app-secret", "fake", "--enabled=false")
	if code, out, errOut := runThreadCLI(t, "bot", "im", "set", "小助手", "--platform", "lark", "--enabled=false"); code == exitCodeOK || !strings.Contains(errOut, "--id") {
		t.Fatalf("自动生成 ID 碰撞应报错并提示指定 --id: code=%d out=%q err=%q", code, out, errOut)
	}
	snap, err = fetchSnapshot("")
	if err != nil {
		t.Fatalf("fetchSnapshot 失败: %v", err)
	}
	configured = protocol.Bot{}
	for _, b := range snap.Bots {
		if b.ID == "bot-2" {
			configured = b
		}
	}
	if len(configured.IMChannels) != 1 {
		t.Fatalf("ID 碰撞后原渠道应完整保留: %+v", configured.IMChannels)
	}
	kept := configured.IMChannels[0]
	if kept.ID != "lark" || kept.Kind != "feishu" || kept.Enabled || kept.Feishu == nil || kept.Feishu.AppID != "demo" || kept.Feishu.AppSecret != "fake" {
		t.Fatalf("原飞书渠道配置或密钥被覆盖: %+v", kept)
	}
}

func TestCLIThreadReopenAndClosedList(t *testing.T) {
	startThreadCLITestServer(t)

	if out := mustThreadCLI(t, "thread", "create", "小助手", "--title", "待关闭项目话题", "--project", "演示项目"); !strings.Contains(out, "已创建会话「待关闭项目话题」") {
		t.Fatalf("thread create 项目话题输出不符: %q", out)
	}
	th := findThreadByTitle(t, "待关闭项目话题")
	mustThreadCLI(t, "thread", "close", "待关闭项目话题")
	if out := mustThreadCLI(t, "thread", "list", "--project", "演示项目"); strings.Contains(out, th.ID) {
		t.Fatalf("已关闭话题不应出现在开放列表: %q", out)
	}
	if out := mustThreadCLI(t, "thread", "list", "--project", "演示项目", "--closed"); !strings.Contains(out, th.ID) || !strings.Contains(out, "待关闭项目话题") || !strings.Contains(out, "[closed]") {
		t.Fatalf("thread list --closed 输出不符: %q", out)
	}
	if code, _, errOut := runThreadCLI(t, "thread", "list", "--closed"); code == exitCodeOK || !strings.Contains(errOut, "--project") {
		t.Fatalf("list --closed 缺少 --project 应报错: code=%d err=%s", code, errOut)
	}
	if out := mustThreadCLI(t, "thread", "reopen", "待关闭项目话题"); !strings.Contains(out, "已重新打开会话「待关闭项目话题」") {
		t.Fatalf("thread reopen 输出不符: %q", out)
	}
	if got := findThreadByTitle(t, "待关闭项目话题"); got.ID != th.ID {
		t.Fatalf("重新打开后应回到开放话题列表: %+v", got)
	}
	if out := mustThreadCLI(t, "thread", "list", "--project", "演示项目", "--closed"); strings.Contains(out, th.ID) {
		t.Fatalf("重新打开后不应再出现在已关闭列表: %q", out)
	}
	if code, _, errOut := runThreadCLI(t, "thread", "reopen", "Lulu"); code == exitCodeOK || !strings.Contains(errOut, "主会话") {
		t.Fatalf("reopen 默认话题应报错: code=%d err=%s", code, errOut)
	}
}
