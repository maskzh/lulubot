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
	case "remove":
		return runBotIMRemove(rest, stdout, stderr)
	case "test":
		return runBotIMTest(rest, stdout, stderr)
	default:
		return failCLI(stderr, "未知 bot im 子命令：%s\n%s", sub, botAdminUsage)
	}
}

func runBotIMShow(args []string, stdout, stderr io.Writer) int {
	if len(args) != 1 {
		_, _ = io.WriteString(stderr, botAdminUsage)
		return exitCodeErr
	}
	snap, ok := fetchProjectSnapshot(stderr)
	if !ok {
		return exitCodeErr
	}
	bot, err := resolveBotArg(args[0], snap.Bots)
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	if len(bot.IMChannels) == 0 {
		_, _ = fmt.Fprintln(stdout, "该 Bot 未配置 IM 渠道")
		return exitCodeOK
	}
	for _, ch := range bot.IMChannels {
		_, _ = fmt.Fprintf(stdout, "渠道：%s（%s）\n", ch.ID, ch.Kind)
		_, _ = fmt.Fprintf(stdout, "状态：%s\n", formatBoolLabel(ch.Enabled, "启用", "禁用"))
		_, _ = fmt.Fprintf(stdout, "策略：chatScope=%s showInDesktop=%t receiveImages=%t\n",
			ch.Policy.ChatScope, ch.Policy.ShowInDesktopTranscript, ch.Policy.ReceiveImages)
		if ch.Feishu != nil {
			_, _ = fmt.Fprintf(stdout, "飞书 App ID：%s\n", defaultDash(ch.Feishu.AppID))
			_, _ = fmt.Fprintf(stdout, "飞书 App Secret：%s\n", formatBoolLabel(strings.TrimSpace(ch.Feishu.AppSecret) != "", "已配置", "未配置"))
			_, _ = fmt.Fprintf(stdout, "飞书域名：%s\n", defaultDash(ch.Feishu.Domain))
		}
	}
	return exitCodeOK
}

func runBotIMSet(args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 {
		_, _ = io.WriteString(stderr, botAdminUsage)
		return exitCodeErr
	}
	botTarget := args[0]
	fs := flag.NewFlagSet("bot im set", flag.ContinueOnError)
	fs.SetOutput(stderr)
	channelID := fs.String("id", "", "渠道 ID（新建缺省等于 platform）")
	platform := fs.String("platform", "", "渠道类型（如 feishu）")
	appID := fs.String("app-id", "", "飞书 App ID")
	appSecret := fs.String("app-secret", "", "飞书 App Secret")
	domain := fs.String("domain", "", "飞书域名（feishu 或 lark）")
	enable := fs.Bool("enable", false, "启用该渠道")
	disable := fs.Bool("disable", false, "禁用该渠道")
	chatScope := fs.String("chat-scope", "", "触发范围策略（如 directOnly / directAndGroupMention）")
	showInDesktop := fs.Bool("show-in-desktop", false, "在桌面端对话流中显示 IM 消息")
	hideInDesktop := fs.Bool("hide-in-desktop", false, "不在桌面端对话流中显示 IM 消息")
	receiveImages := fs.Bool("receive-images", false, "接收 IM 图片消息")
	ignoreImages := fs.Bool("ignore-images", false, "忽略 IM 图片消息")
	if err := fs.Parse(args[1:]); err != nil {
		return exitCodeErr
	}
	if fs.NArg() > 0 {
		_, _ = fmt.Fprintf(stderr, "不支持的多余参数：%v\n", fs.Args())
		return exitCodeErr
	}
	visited := make(map[string]bool)
	fs.Visit(func(f *flag.Flag) { visited[f.Name] = true })
	if len(visited) == 0 {
		_, _ = fmt.Fprintln(stderr, "没有指定要修改的字段")
		return exitCodeErr
	}
	if visited["enable"] && visited["disable"] {
		_, _ = fmt.Fprintln(stderr, "--enable 与 --disable 不能同时使用")
		return exitCodeErr
	}
	if visited["show-in-desktop"] && visited["hide-in-desktop"] {
		_, _ = fmt.Fprintln(stderr, "--show-in-desktop 与 --hide-in-desktop 不能同时使用")
		return exitCodeErr
	}
	if visited["receive-images"] && visited["ignore-images"] {
		_, _ = fmt.Fprintln(stderr, "--receive-images 与 --ignore-images 不能同时使用")
		return exitCodeErr
	}

	snap, ok := fetchProjectSnapshot(stderr)
	if !ok {
		return exitCodeErr
	}
	bot, err := resolveBotArg(botTarget, snap.Bots)
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}

	selectID := strings.TrimSpace(*channelID)
	selectKind := strings.TrimSpace(*platform)
	var cfg protocol.IMChannelConfig
	found := false
	if selectID != "" || selectKind != "" {
		existing, findErr := findIMChannel(bot, selectID, selectKind)
		if findErr == nil {
			cfg, found = existing, true
		} else if selectID != "" && len(bot.IMChannels) > 0 {
			_, _ = fmt.Fprintf(stderr, "%v\n", findErr)
			return exitCodeErr
		}
	} else if len(bot.IMChannels) == 1 {
		cfg, found = bot.IMChannels[0], true
	} else if len(bot.IMChannels) > 1 {
		_, _ = fmt.Fprintln(stderr, "该 Bot 有多个 IM 渠道，请用 --id 或 --platform 指定")
		return exitCodeErr
	}
	if found {
		if cfg.Feishu != nil {
			feishu := *cfg.Feishu
			cfg.Feishu = &feishu
		}
	} else {
		if selectKind == "" {
			_, _ = fmt.Fprintln(stderr, "新建 IM 渠道需要指定 --platform")
			return exitCodeErr
		}
		cfg = protocol.IMChannelConfig{
			ID:      selectKind,
			Kind:    selectKind,
			Enabled: true,
			Policy:  protocol.DefaultIMChannelPolicy(),
		}
	}

	if visited["id"] {
		if selectID == "" {
			_, _ = fmt.Fprintln(stderr, "渠道 ID 不能为空")
			return exitCodeErr
		}
		cfg.ID = selectID
	}
	if visited["platform"] {
		if selectKind == "" {
			_, _ = fmt.Fprintln(stderr, "渠道类型不能为空")
			return exitCodeErr
		}
		cfg.Kind = selectKind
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
	if visited["enable"] {
		cfg.Enabled = *enable
	}
	if visited["disable"] {
		cfg.Enabled = !*disable
	}
	if visited["chat-scope"] {
		scope := strings.TrimSpace(*chatScope)
		if scope == "" {
			_, _ = fmt.Fprintln(stderr, "--chat-scope 不能为空")
			return exitCodeErr
		}
		cfg.Policy.ChatScope = scope
	}
	if visited["show-in-desktop"] {
		cfg.Policy.ShowInDesktopTranscript = *showInDesktop
	}
	if visited["hide-in-desktop"] {
		cfg.Policy.ShowInDesktopTranscript = !*hideInDesktop
	}
	if visited["receive-images"] {
		cfg.Policy.ReceiveImages = *receiveImages
	}
	if visited["ignore-images"] {
		cfg.Policy.ReceiveImages = !*ignoreImages
	}

	if _, err := callRPC(protocol.MethodUpdateIMChannel, map[string]any{"config": cfg, "bot": bot}); err != nil {
		_, _ = fmt.Fprintf(stderr, "更新 IM 渠道失败：%v\n", err)
		return exitCodeErr
	}
	_, _ = fmt.Fprintf(stdout, "已更新 Bot「%s」的 IM 渠道 %s（%s）\n", bot.Name, cfg.ID, formatBoolLabel(cfg.Enabled, "启用", "禁用"))
	return exitCodeOK
}

func ensureFeishuConfig(cfg *protocol.IMChannelConfig) {
	if cfg.Feishu == nil {
		cfg.Feishu = &protocol.FeishuChannelConfig{Domain: protocol.FeishuDomainChina}
	}
}

func runBotIMRemove(args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 {
		_, _ = io.WriteString(stderr, botAdminUsage)
		return exitCodeErr
	}
	botTarget := args[0]
	fs := flag.NewFlagSet("bot im remove", flag.ContinueOnError)
	fs.SetOutput(stderr)
	channelID := fs.String("id", "", "渠道 ID（仅配置一个渠道时可省略）")
	if err := fs.Parse(args[1:]); err != nil {
		return exitCodeErr
	}
	if fs.NArg() > 0 {
		_, _ = fmt.Fprintf(stderr, "不支持的多余参数：%v\n", fs.Args())
		return exitCodeErr
	}
	snap, ok := fetchProjectSnapshot(stderr)
	if !ok {
		return exitCodeErr
	}
	bot, err := resolveBotArg(botTarget, snap.Bots)
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	ch, err := findIMChannel(bot, strings.TrimSpace(*channelID), "")
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	if _, err := callRPC(protocol.MethodRemoveIMChannel, map[string]any{"id": ch.ID, "bot": bot}); err != nil {
		_, _ = fmt.Fprintf(stderr, "移除 IM 渠道失败：%v\n", err)
		return exitCodeErr
	}
	_, _ = fmt.Fprintf(stdout, "已移除 Bot「%s」的 IM 渠道 %s\n", bot.Name, ch.ID)
	return exitCodeOK
}

func runBotIMTest(args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 {
		_, _ = io.WriteString(stderr, botAdminUsage)
		return exitCodeErr
	}
	botTarget := args[0]
	fs := flag.NewFlagSet("bot im test", flag.ContinueOnError)
	fs.SetOutput(stderr)
	channelID := fs.String("id", "", "渠道 ID（仅配置一个渠道时可省略）")
	if err := fs.Parse(args[1:]); err != nil {
		return exitCodeErr
	}
	if fs.NArg() > 0 {
		_, _ = fmt.Fprintf(stderr, "不支持的多余参数：%v\n", fs.Args())
		return exitCodeErr
	}
	snap, ok := fetchProjectSnapshot(stderr)
	if !ok {
		return exitCodeErr
	}
	bot, err := resolveBotArg(botTarget, snap.Bots)
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	ch, err := findIMChannel(bot, strings.TrimSpace(*channelID), "")
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	reply, err := callRPC(protocol.MethodTestIMConnection, map[string]any{"config": ch})
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "测试 IM 连接失败：%v\n", err)
		return exitCodeErr
	}
	if reply.Kind != protocol.ReplyKindIMTest || reply.IMTest == nil {
		_, _ = fmt.Fprintln(stderr, "lulubot server 返回了非预期的应答类型")
		return exitCodeErr
	}
	line := reply.IMTest.Detail
	if reply.IMTest.BotDisplayName != nil && strings.TrimSpace(*reply.IMTest.BotDisplayName) != "" {
		line = fmt.Sprintf("%s（Bot：%s）", line, strings.TrimSpace(*reply.IMTest.BotDisplayName))
	}
	_, _ = fmt.Fprintln(stdout, line)
	return exitCodeOK
}

// findIMChannel 按渠道 ID 或类型在 Bot 的 IM 渠道中选择唯一目标。
func findIMChannel(bot protocol.Bot, channelID, kind string) (protocol.IMChannelConfig, error) {
	if channelID != "" {
		for _, ch := range bot.IMChannels {
			if ch.ID == channelID {
				return ch, nil
			}
		}
		return protocol.IMChannelConfig{}, fmt.Errorf("找不到 IM 渠道「%s」", channelID)
	}
	if kind != "" {
		for _, ch := range bot.IMChannels {
			if ch.Kind == kind {
				return ch, nil
			}
		}
		return protocol.IMChannelConfig{}, fmt.Errorf("找不到类型为「%s」的 IM 渠道", kind)
	}
	if len(bot.IMChannels) == 0 {
		return protocol.IMChannelConfig{}, fmt.Errorf("该 Bot 未配置 IM 渠道")
	}
	if len(bot.IMChannels) == 1 {
		return bot.IMChannels[0], nil
	}
	ids := make([]string, 0, len(bot.IMChannels))
	for _, ch := range bot.IMChannels {
		ids = append(ids, ch.ID)
	}
	return protocol.IMChannelConfig{}, fmt.Errorf("该 Bot 有多个 IM 渠道，请用 --id 指定：%s", strings.Join(ids, "、"))
}

func runBotRefreshUsage(args []string, stdout, stderr io.Writer) int {
	if len(args) != 1 {
		_, _ = io.WriteString(stderr, botAdminUsage)
		return exitCodeErr
	}
	snap, ok := fetchProjectSnapshot(stderr)
	if !ok {
		return exitCodeErr
	}
	bot, err := resolveBotArg(args[0], snap.Bots)
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	if _, err := callRPC(protocol.MethodRefreshBotUsage, map[string]any{"botId": bot.ID}); err != nil {
		_, _ = fmt.Fprintf(stderr, "刷新用量失败：%v\n", err)
		return exitCodeErr
	}
	_, _ = fmt.Fprintf(stdout, "已刷新 Bot「%s」的配额用量\n", bot.Name)
	return exitCodeOK
}
