package main

import (
	"fmt"
	"io"
	"strings"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// group 子命令帮助说明。
const groupCmdUsage = `用法：
  lulubot group list                                      列出全部群聊
  lulubot group create <群名> <Bot> [Bot...]              创建群聊（成员为 Bot ID 或名称）
  lulubot group rename <群> <新名称>                       重命名群聊
  lulubot group delete <群>                               删除群聊
  lulubot group remove-member <群> <Bot>                  移出群成员
  lulubot group send <群> <消息>                           向群聊发送用户消息
`

func runGroup(args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 || args[0] == "help" || args[0] == "-h" || args[0] == "--help" {
		_, _ = io.WriteString(stdout, groupCmdUsage)
		return exitCodeOK
	}
	sub := args[0]
	rest := args[1:]
	switch sub {
	case "list":
		return runGroupList(stdout, stderr)
	case "create":
		return runGroupCreate(rest, stdout, stderr)
	case "rename":
		return runGroupRename(rest, stdout, stderr)
	case "delete":
		return runGroupDelete(rest, stdout, stderr)
	case "remove-member":
		return runGroupRemoveMember(rest, stdout, stderr)
	case "send":
		return runGroupSend(rest, stdout, stderr)
	default:
		_, _ = fmt.Fprintf(stderr, "未知 group 子命令：%s\n%s", sub, groupCmdUsage)
		return exitCodeErr
	}
}

func runGroupList(stdout, stderr io.Writer) int {
	snap, err := fetchSnapshot("")
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	if len(snap.Groups) == 0 {
		_, _ = fmt.Fprintln(stdout, "还没有群聊")
		return exitCodeOK
	}
	for _, g := range snap.Groups {
		pin := ""
		if g.IsPinned {
			pin = " [已置顶]"
		}
		_, _ = fmt.Fprintf(stdout, "%s  %s%s  成员：%s\n", g.ID, g.Name, pin, groupMemberNames(snap, g.MemberIDs))
	}
	return exitCodeOK
}

func runGroupCreate(args []string, stdout, stderr io.Writer) int {
	if len(args) < 2 {
		_, _ = io.WriteString(stderr, groupCmdUsage)
		return exitCodeErr
	}
	name := strings.TrimSpace(args[0])
	if name == "" {
		_, _ = fmt.Fprintln(stderr, "群名不能为空")
		return exitCodeErr
	}
	snap, err := fetchSnapshot("")
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	memberIDs := make([]string, 0, len(args)-1)
	for _, ref := range args[1:] {
		bot, err := resolveBotArg(ref, snap.Bots)
		if err != nil {
			_, _ = fmt.Fprintf(stderr, "%v\n", err)
			return exitCodeErr
		}
		memberIDs = append(memberIDs, bot.ID)
	}
	reply, err := callRPC(protocol.MethodCreateGroup, map[string]any{"name": name, "memberIds": memberIDs})
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "创建群聊失败：%v\n", err)
		return exitCodeErr
	}
	if reply.Kind != protocol.ReplyKindGroup || reply.Group == nil {
		_, _ = fmt.Fprintln(stderr, "lulubot server 返回了非预期的应答类型")
		return exitCodeErr
	}
	_, _ = fmt.Fprintf(stdout, "已创建群聊「%s」（%s）\n", reply.Group.Name, reply.Group.ID)
	return exitCodeOK
}

func runGroupRename(args []string, stdout, stderr io.Writer) int {
	if len(args) != 2 || strings.TrimSpace(args[1]) == "" {
		_, _ = io.WriteString(stderr, groupCmdUsage)
		return exitCodeErr
	}
	snap, err := fetchSnapshot("")
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	group, err := resolveGroupArg(snap, args[0])
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	name := strings.TrimSpace(args[1])
	if _, err := callRPC(protocol.MethodRenameGroup, map[string]any{"group": group, "name": name}); err != nil {
		_, _ = fmt.Fprintf(stderr, "重命名群聊失败：%v\n", err)
		return exitCodeErr
	}
	_, _ = fmt.Fprintf(stdout, "已把群聊 %s 重命名为「%s」\n", group.ID, name)
	return exitCodeOK
}

func runGroupDelete(args []string, stdout, stderr io.Writer) int {
	if len(args) != 1 {
		_, _ = io.WriteString(stderr, groupCmdUsage)
		return exitCodeErr
	}
	snap, err := fetchSnapshot("")
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	group, err := resolveGroupArg(snap, args[0])
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	if _, err := callRPC(protocol.MethodDeleteGroup, map[string]any{"group": group}); err != nil {
		_, _ = fmt.Fprintf(stderr, "删除群聊失败：%v\n", err)
		return exitCodeErr
	}
	_, _ = fmt.Fprintf(stdout, "已删除群聊「%s」（%s）\n", group.Name, group.ID)
	return exitCodeOK
}

func runGroupRemoveMember(args []string, stdout, stderr io.Writer) int {
	if len(args) != 2 {
		_, _ = io.WriteString(stderr, groupCmdUsage)
		return exitCodeErr
	}
	snap, err := fetchSnapshot("")
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	group, err := resolveGroupArg(snap, args[0])
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	bot, err := resolveBotArg(args[1], snap.Bots)
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	if _, err := callRPC(protocol.MethodRemoveMember, map[string]any{"group": group, "bot": bot}); err != nil {
		_, _ = fmt.Fprintf(stderr, "移出群成员失败：%v\n", err)
		return exitCodeErr
	}
	_, _ = fmt.Fprintf(stdout, "已把「%s」移出群聊「%s」\n", bot.Name, group.Name)
	return exitCodeOK
}

func runGroupSend(args []string, stdout, stderr io.Writer) int {
	if len(args) < 2 {
		_, _ = io.WriteString(stderr, groupCmdUsage)
		return exitCodeErr
	}
	message := strings.Join(args[1:], " ")
	snap, err := fetchSnapshot("")
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	group, err := resolveGroupArg(snap, args[0])
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	if _, err := callRPC(protocol.MethodPostGroupMessage, map[string]any{"groupId": group.ID, "prompt": message}); err != nil {
		_, _ = fmt.Fprintf(stderr, "发送群聊消息失败：%v\n", err)
		return exitCodeErr
	}
	_, _ = fmt.Fprintf(stdout, "已发送到群聊「%s」\n", group.Name)
	return exitCodeOK
}
