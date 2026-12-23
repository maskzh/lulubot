package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"os"
	"strings"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// tailnet、生成内容、服务控制与语音转文字子命令帮助说明。
const (
	tailnetCmdUsage = `用法：
  lulubot tailnet status    查看内嵌 Tailscale 节点状态
  lulubot tailnet peers     查看 tailnet 其他设备
  lulubot tailnet logout    退出内嵌 Tailscale 节点登录
`
	contentCmdUsage = `用法：
  lulubot content list [--bot <Bot>] [--kind web|image|video]   列出生成内容
  lulubot content delete <生成内容 ID>                           删除生成内容
`
	serviceCmdUsage = `用法：
  lulubot reload              从磁盘重读服务端状态
  lulubot refresh             刷新所有 Bot 运行状态
  lulubot stop [--shutdown]   停止服务（默认仅退出当前进程，--shutdown 彻底停托管运行时）
  lulubot transcribe <音频文件> 调用服务端语音转文字并输出文本
  lulubot mcp call <Bot> <工具名> [--args <JSON>]  以指定 Bot 身份调用内置 MCP 工具
`
)

func runTailnet(args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 || args[0] == "help" || args[0] == "-h" || args[0] == "--help" {
		_, _ = io.WriteString(stdout, tailnetCmdUsage)
		return exitCodeOK
	}
	switch args[0] {
	case "status":
		reply, err := callRPC(protocol.MethodTailnetStatus, nil)
		if err != nil {
			_, _ = fmt.Fprintf(stderr, "查询 Tailnet 状态失败：%v\n", err)
			return exitCodeErr
		}
		if reply.Kind != protocol.ReplyKindTailnetStatus || reply.TailnetStatus == nil {
			_, _ = fmt.Fprintln(stderr, "lulubot server 返回了非预期的应答类型")
			return exitCodeErr
		}
		printTailnetStatus(stdout, *reply.TailnetStatus)
		return exitCodeOK
	case "peers":
		reply, err := callRPC(protocol.MethodTailnetPeers, nil)
		if err != nil {
			_, _ = fmt.Fprintf(stderr, "查询 Tailnet 设备失败：%v\n", err)
			return exitCodeErr
		}
		if reply.Kind != protocol.ReplyKindTailnetPeers || reply.TailnetPeers == nil {
			_, _ = fmt.Fprintln(stderr, "lulubot server 返回了非预期的应答类型")
			return exitCodeErr
		}
		if len(reply.TailnetPeers.Peers) == 0 {
			_, _ = fmt.Fprintln(stdout, "没有其他在线设备")
			return exitCodeOK
		}
		for _, peer := range reply.TailnetPeers.Peers {
			online := "离线"
			if peer.Online {
				online = "在线"
			}
			_, _ = fmt.Fprintf(stdout, "%s  %s  %s  %s  %s\n",
				peer.Name, peer.DNSName, defaultDash(formatOptionalText(peer.Address)), online, defaultDash(formatOptionalText(peer.OS)))
		}
		return exitCodeOK
	case "logout":
		if _, err := callRPC(protocol.MethodTailnetLogout, nil); err != nil {
			_, _ = fmt.Fprintf(stderr, "退出 Tailnet 登录失败：%v\n", err)
			return exitCodeErr
		}
		_, _ = fmt.Fprintln(stdout, "已退出内嵌 Tailscale 节点登录")
		return exitCodeOK
	default:
		_, _ = fmt.Fprintf(stderr, "未知 tailnet 子命令：%s\n%s", args[0], tailnetCmdUsage)
		return exitCodeErr
	}
}

func printTailnetStatus(w io.Writer, st protocol.TailnetStatus) {
	label := st.State
	switch st.State {
	case protocol.TailnetStateDisabled:
		label = "未启用"
	case protocol.TailnetStateStarting:
		label = "启动中"
	case protocol.TailnetStateNeedsLogin:
		label = "等待登录"
	case protocol.TailnetStateRunning:
		label = "运行中"
	case protocol.TailnetStateFailed:
		label = "失败"
	}
	_, _ = fmt.Fprintf(w, "状态：%s\n", label)
	if st.AuthURL != nil && *st.AuthURL != "" {
		_, _ = fmt.Fprintf(w, "登录地址：%s\n", *st.AuthURL)
	}
	if st.Message != nil && *st.Message != "" {
		_, _ = fmt.Fprintf(w, "信息：%s\n", *st.Message)
	}
	if st.DNSName != nil && *st.DNSName != "" {
		_, _ = fmt.Fprintf(w, "域名：%s\n", *st.DNSName)
	}
	if st.Address != nil && *st.Address != "" {
		_, _ = fmt.Fprintf(w, "地址：%s\n", *st.Address)
	}
	if st.Relay != nil && *st.Relay != "" {
		_, _ = fmt.Fprintf(w, "中继：%s\n", *st.Relay)
	}
	if st.PeerCount != nil {
		_, _ = fmt.Fprintf(w, "设备数：%d\n", *st.PeerCount)
	}
	if st.KeyExpiry != nil && !st.KeyExpiry.IsZero() {
		_, _ = fmt.Fprintf(w, "密钥过期：%s\n", st.KeyExpiry.Local().Format(cliDetailTimeLayout))
	}
}

func runContent(args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 || args[0] == "help" || args[0] == "-h" || args[0] == "--help" {
		_, _ = io.WriteString(stdout, contentCmdUsage)
		return exitCodeOK
	}
	switch args[0] {
	case "list":
		return runContentList(args[1:], stdout, stderr)
	case "delete":
		if len(args) != 2 {
			_, _ = io.WriteString(stderr, contentCmdUsage)
			return exitCodeErr
		}
		id := strings.TrimSpace(args[1])
		if _, err := callRPC(protocol.MethodDeleteGeneratedContent, map[string]any{"id": id}); err != nil {
			_, _ = fmt.Fprintf(stderr, "删除生成内容失败：%v\n", err)
			return exitCodeErr
		}
		_, _ = fmt.Fprintf(stdout, "已删除生成内容 %s\n", id)
		return exitCodeOK
	default:
		_, _ = fmt.Fprintf(stderr, "未知 content 子命令：%s\n%s", args[0], contentCmdUsage)
		return exitCodeErr
	}
}

func runContentList(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("content list", flag.ContinueOnError)
	fs.SetOutput(stderr)
	botFilter := fs.String("bot", "", "只列出指定 Bot 的生成内容")
	kindFilter := fs.String("kind", "", "只列出指定类型（web / image / video）")
	if err := fs.Parse(args); err != nil {
		return exitCodeErr
	}
	if fs.NArg() > 0 {
		_, _ = io.WriteString(stderr, contentCmdUsage)
		return exitCodeErr
	}
	snap, err := fetchSnapshot("")
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	var botID string
	if strings.TrimSpace(*botFilter) != "" {
		bot, err := resolveBotArg(*botFilter, snap.Bots)
		if err != nil {
			_, _ = fmt.Fprintf(stderr, "%v\n", err)
			return exitCodeErr
		}
		botID = bot.ID
	}
	kind := strings.TrimSpace(*kindFilter)
	count := 0
	for _, meta := range snap.GeneratedContents {
		if botID != "" && (meta.BotID == nil || *meta.BotID != botID) {
			continue
		}
		if kind != "" && meta.Kind != kind {
			continue
		}
		count++
		_, _ = fmt.Fprintf(stdout, "%s  %s  v%d  %s  Bot=%s  %s\n",
			meta.ID, meta.Kind, meta.CurrentVersion, meta.Title, defaultDash(formatOptionalText(meta.BotName)),
			meta.UpdatedAt.Local().Format(cliListTimeLayout))
	}
	if count == 0 {
		_, _ = fmt.Fprintln(stdout, "没有生成内容")
	}
	return exitCodeOK
}

func runReload(stdout, stderr io.Writer) int {
	if _, err := callRPC(protocol.MethodReload, nil); err != nil {
		_, _ = fmt.Fprintf(stderr, "重载失败：%v\n", err)
		return exitCodeErr
	}
	_, _ = fmt.Fprintln(stdout, "已从磁盘重新加载服务端状态")
	return exitCodeOK
}

func runRefresh(stdout, stderr io.Writer) int {
	if _, err := callRPC(protocol.MethodRefreshBotStates, nil); err != nil {
		_, _ = fmt.Fprintf(stderr, "刷新 Bot 状态失败：%v\n", err)
		return exitCodeErr
	}
	_, _ = fmt.Fprintln(stdout, "已刷新 Bot 运行状态")
	return exitCodeOK
}

func runStop(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("stop", flag.ContinueOnError)
	fs.SetOutput(stderr)
	shutdown := fs.Bool("shutdown", false, "彻底关闭服务端及托管运行时")
	if err := fs.Parse(args); err != nil {
		return exitCodeErr
	}
	if fs.NArg() > 0 {
		_, _ = io.WriteString(stderr, serviceCmdUsage)
		return exitCodeErr
	}
	method := protocol.MethodStopServer
	label := "已请求退出服务端进程"
	if *shutdown {
		method = protocol.MethodShutdown
		label = "已请求关闭服务端及托管运行时"
	}
	if _, err := callRPC(method, nil); err != nil {
		_, _ = fmt.Fprintf(stderr, "停止失败：%v\n", err)
		return exitCodeErr
	}
	_, _ = fmt.Fprintln(stdout, label)
	return exitCodeOK
}

func runTranscribe(args []string, stdout, stderr io.Writer) int {
	if len(args) != 1 {
		_, _ = io.WriteString(stderr, serviceCmdUsage)
		return exitCodeErr
	}
	data, err := os.ReadFile(args[0])
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "读取音频文件失败：%v\n", err)
		return exitCodeErr
	}
	if len(data) == 0 {
		_, _ = fmt.Fprintln(stderr, "音频文件为空")
		return exitCodeErr
	}
	reply, err := callRPC(protocol.MethodTranscribeAudio, map[string]any{"audio": data})
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "语音转文字失败：%v\n", err)
		return exitCodeErr
	}
	if reply.Kind != protocol.ReplyKindText || reply.Text == nil {
		_, _ = fmt.Fprintln(stderr, "lulubot server 返回了非预期的应答类型")
		return exitCodeErr
	}
	_, _ = fmt.Fprintln(stdout, *reply.Text)
	return exitCodeOK
}

func runMCPCall(args []string, stdout, stderr io.Writer) int {
	if len(args) < 2 {
		_, _ = io.WriteString(stderr, serviceCmdUsage)
		return exitCodeErr
	}
	botTarget := args[0]
	tool := strings.TrimSpace(args[1])
	fs := flag.NewFlagSet("mcp call", flag.ContinueOnError)
	fs.SetOutput(stderr)
	argsRaw := fs.String("args", "{}", "工具参数 JSON 对象")
	if err := fs.Parse(args[2:]); err != nil {
		return exitCodeErr
	}
	if fs.NArg() > 0 || tool == "" {
		_, _ = io.WriteString(stderr, serviceCmdUsage)
		return exitCodeErr
	}
	var arguments map[string]any
	if err := json.Unmarshal([]byte(strings.TrimSpace(*argsRaw)), &arguments); err != nil {
		_, _ = fmt.Fprintf(stderr, "--args 不是合法 JSON 对象：%v\n", err)
		return exitCodeErr
	}
	if arguments == nil {
		arguments = map[string]any{}
	}
	snap, err := fetchSnapshot("")
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	bot, err := resolveBotArg(botTarget, snap.Bots)
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	text, err := callMCPTool(bot.ID, tool, arguments)
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "调用工具失败：%v\n", err)
		return exitCodeErr
	}
	_, _ = fmt.Fprintln(stdout, text)
	return exitCodeOK
}
