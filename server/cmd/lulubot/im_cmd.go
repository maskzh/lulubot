package main

import (
	"flag"
	"fmt"
	"io"
	"strings"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

func runBotIM(args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 || isHelpArg(args[0]) {
		_, _ = io.WriteString(stdout, botAdminUsage)
		return exitCodeOK
	}
	sub, rest := args[0], args[1:]
	switch sub {
	case "show":
		return runBotIMShow(rest, stdout, stderr)
	case "set":
		return runBotIMSet(rest, stdout, stderr)
	case "remove", "test":
		return runBotIMChannelAction(sub, rest, stdout, stderr)
	default:
		return failCLI(stderr, "未知 bot im 子命令：%s\n%s", sub, botAdminUsage)
	}
}

func runBotIMShow(args []string, stdout, stderr io.Writer) int {
	if len(args) != 1 {
		return failCLI(stderr, "%s", botAdminUsage)
	}
	bot, _, ok := resolveBotForCLI(args[0], stderr)
	if !ok {
		return exitCodeErr
	}
	if len(bot.IMChannels) == 0 {
		_, _ = fmt.Fprintln(stdout, "该 Bot 未配置 IM 渠道")
		return exitCodeOK
	}
	for _, ch := range bot.IMChannels {
		_, _ = fmt.Fprintf(stdout, "渠道：%s（%s）\n状态：%s\n策略：chatScope=%s showInDesktop=%t receiveImages=%t\n",
			ch.ID, ch.Kind, formatBoolLabel(ch.Enabled, "启用", "禁用"),
			ch.Policy.ChatScope, ch.Policy.ShowInDesktopTranscript, ch.Policy.ReceiveImages)
		if f := ch.Feishu; f != nil {
			_, _ = fmt.Fprintf(stdout, "飞书 App ID：%s\n飞书 App Secret：%s\n飞书域名：%s\n",
				defaultDash(f.AppID), formatBoolLabel(strings.TrimSpace(f.AppSecret) != "", "已配置", "未配置"), defaultDash(f.Domain))
		}
	}
	return exitCodeOK
}

func runBotIMSet(args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 {
		return failCLI(stderr, "%s", botAdminUsage)
	}
	fs := flag.NewFlagSet("bot im set", flag.ContinueOnError)
	fs.SetOutput(stderr)
	channelID := fs.String("id", "", "渠道 ID（新建缺省等于 platform）")
	platform := fs.String("platform", "", "渠道类型（如 feishu）")
	appID := fs.String("app-id", "", "飞书 App ID")
	appSecret := fs.String("app-secret", "", "飞书 App Secret")
	domain := fs.String("domain", "", "飞书域名（feishu 或 lark）")
	enabled := fs.Bool("enabled", true, "启用该渠道（--enabled=false 禁用）")
	chatScope := fs.String("chat-scope", "", "触发范围策略（如 directOnly / directAndGroupMention）")
	showInDesktop := fs.Bool("show-in-desktop", true, "在桌面端对话流中显示 IM 消息（=false 隐藏）")
	receiveImages := fs.Bool("receive-images", true, "接收 IM 图片消息（=false 忽略）")
	if err := fs.Parse(args[1:]); err != nil {
		return exitCodeErr
	}
	if fs.NArg() > 0 {
		return failCLI(stderr, "存在多余参数，布尔开关请用 --enabled=false 等格式")
	}
	visited := make(map[string]bool)
	fs.Visit(func(f *flag.Flag) { visited[f.Name] = true })
	if len(visited) == 0 {
		return failCLI(stderr, "没有指定要修改的字段")
	}
	selectID, selectKind := strings.TrimSpace(*channelID), strings.TrimSpace(*platform)
	if visited["id"] && selectID == "" {
		return failCLI(stderr, "渠道 ID 不能为空")
	}
	if visited["platform"] && selectKind == "" {
		return failCLI(stderr, "渠道类型不能为空")
	}
	bot, _, ok := resolveBotForCLI(args[0], stderr)
	if !ok {
		return exitCodeErr
	}
	if len(bot.IMChannels) == 0 && selectKind == "" {
		return failCLI(stderr, "新建 IM 渠道需要指定 --platform")
	}
	cfg, found, err := lookupIMChannel(bot, selectID, selectKind)
	if err != nil {
		return failCLI(stderr, "%v", err)
	}
	if found {
		if cfg.Feishu != nil {
			feishu := *cfg.Feishu
			cfg.Feishu = &feishu
		}
	} else {
		id := selectID
		if id == "" {
			id = selectKind
		}
		for _, ch := range bot.IMChannels {
			if ch.ID == id {
				return failCLI(stderr, "渠道 ID「%s」已被其他类型「%s」的渠道占用，请用 --id 指定新 ID", id, ch.Kind)
			}
		}
		cfg = protocol.IMChannelConfig{ID: id, Kind: selectKind, Enabled: true, Policy: protocol.DefaultIMChannelPolicy()}
	}
	if visited["app-id"] {
		ensureFeishuConfig(&cfg)
		cfg.Feishu.AppID = strings.TrimSpace(*appID)
	}
	if visited["app-secret"] {
		ensureFeishuConfig(&cfg)
		cfg.Feishu.AppSecret = strings.TrimSpace(*appSecret)
	}
	if visited["domain"] {
		ensureFeishuConfig(&cfg)
		cfg.Feishu.Domain = strings.TrimSpace(*domain)
		if cfg.Feishu.Domain == "" {
			cfg.Feishu.Domain = protocol.FeishuDomainChina
		}
	}
	if visited["enabled"] {
		cfg.Enabled = *enabled
	}
	if visited["chat-scope"] {
		if cfg.Policy.ChatScope = strings.TrimSpace(*chatScope); cfg.Policy.ChatScope == "" {
			return failCLI(stderr, "--chat-scope 不能为空")
		}
	}
	if visited["show-in-desktop"] {
		cfg.Policy.ShowInDesktopTranscript = *showInDesktop
	}
	if visited["receive-images"] {
		cfg.Policy.ReceiveImages = *receiveImages
	}
	if _, err := callRPC(protocol.MethodUpdateIMChannel, map[string]any{"config": cfg, "bot": bot}); err != nil {
		return failCLI(stderr, "更新 IM 渠道失败：%v", err)
	}
	_, _ = fmt.Fprintf(stdout, "已更新 Bot「%s」的 IM 渠道 %s（%s）\n", bot.Name, cfg.ID, formatBoolLabel(cfg.Enabled, "启用", "禁用"))
	return exitCodeOK
}

func ensureFeishuConfig(cfg *protocol.IMChannelConfig) {
	if cfg.Feishu == nil {
		cfg.Feishu = &protocol.FeishuChannelConfig{Domain: protocol.FeishuDomainChina}
	}
}

func runBotIMChannelAction(action string, args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 {
		return failCLI(stderr, "%s", botAdminUsage)
	}
	fs := flag.NewFlagSet("bot im "+action, flag.ContinueOnError)
	fs.SetOutput(stderr)
	channelID := fs.String("id", "", "渠道 ID（仅配置一个渠道时可省略）")
	if err := fs.Parse(args[1:]); err != nil {
		return exitCodeErr
	}
	if fs.NArg() > 0 {
		return failCLI(stderr, "存在多余参数")
	}
	bot, _, ok := resolveBotForCLI(args[0], stderr)
	if !ok {
		return exitCodeErr
	}
	ch, _, err := lookupIMChannel(bot, strings.TrimSpace(*channelID), "")
	if err != nil {
		return failCLI(stderr, "%v", err)
	}
	if action == "remove" {
		if _, err := callRPC(protocol.MethodRemoveIMChannel, map[string]any{"id": ch.ID, "bot": bot}); err != nil {
			return failCLI(stderr, "移除 IM 渠道失败：%v", err)
		}
		_, _ = fmt.Fprintf(stdout, "已移除 Bot「%s」的 IM 渠道 %s\n", bot.Name, ch.ID)
		return exitCodeOK
	}
	reply, err := callRPC(protocol.MethodTestIMConnection, map[string]any{"config": ch})
	if err != nil {
		return failCLI(stderr, "测试 IM 连接失败：%v", err)
	}
	if reply.Kind != protocol.ReplyKindIMTest || reply.IMTest == nil {
		return failCLI(stderr, "lulubot server 返回了非预期的应答类型")
	}
	line := reply.IMTest.Detail
	if name := reply.IMTest.BotDisplayName; name != nil && strings.TrimSpace(*name) != "" {
		line = fmt.Sprintf("%s（Bot：%s）", line, strings.TrimSpace(*name))
	}
	_, _ = fmt.Fprintln(stdout, line)
	return exitCodeOK
}

// lookupIMChannel 按渠道 ID 或类型查找 Bot 的 IM 渠道；未命中且已指定类型时 found=false 表示可新建。
func lookupIMChannel(bot protocol.Bot, channelID, kind string) (protocol.IMChannelConfig, bool, error) {
	if channelID != "" {
		for _, ch := range bot.IMChannels {
			if ch.ID != channelID {
				continue
			}
			if kind != "" && ch.Kind != kind {
				return protocol.IMChannelConfig{}, false, fmt.Errorf("渠道 %s 的类型为「%s」，与 --platform「%s」冲突", ch.ID, ch.Kind, kind)
			}
			return ch, true, nil
		}
		if kind != "" {
			return protocol.IMChannelConfig{}, false, nil
		}
		return protocol.IMChannelConfig{}, false, fmt.Errorf("找不到 IM 渠道「%s」", channelID)
	}
	var matched []protocol.IMChannelConfig
	for _, ch := range bot.IMChannels {
		if kind == "" || ch.Kind == kind {
			matched = append(matched, ch)
		}
	}
	if len(matched) == 1 {
		return matched[0], true, nil
	}
	if len(matched) > 1 {
		ids := make([]string, 0, len(matched))
		for _, ch := range matched {
			ids = append(ids, ch.ID)
		}
		if kind == "" {
			return protocol.IMChannelConfig{}, false, fmt.Errorf("该 Bot 有多个 IM 渠道，请用 --id 或 --platform 指定：%s", strings.Join(ids, "、"))
		}
		return protocol.IMChannelConfig{}, false, fmt.Errorf("存在多条类型为「%s」的 IM 渠道，请用 --id 指定：%s", kind, strings.Join(ids, "、"))
	}
	if kind == "" {
		return protocol.IMChannelConfig{}, false, fmt.Errorf("该 Bot 未配置 IM 渠道")
	}
	return protocol.IMChannelConfig{}, false, nil
}

func runBotRefreshUsage(args []string, stdout, stderr io.Writer) int {
	if len(args) != 1 {
		return failCLI(stderr, "%s", botAdminUsage)
	}
	bot, _, ok := resolveBotForCLI(args[0], stderr)
	if !ok {
		return exitCodeErr
	}
	if _, err := callRPC(protocol.MethodRefreshBotUsage, map[string]any{"botId": bot.ID}); err != nil {
		return failCLI(stderr, "刷新用量失败：%v", err)
	}
	_, _ = fmt.Fprintf(stdout, "已刷新 Bot「%s」的配额用量\n", bot.Name)
	return exitCodeOK
}
