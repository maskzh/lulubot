package main

import (
	"flag"
	"fmt"
	"io"
	"strings"

	"github.com/maskzh/lulubot/server/internal/protocol"
)

// agent 管理子命令帮助说明。
const agentAdminUsage = `用法：
  lulubot agent list                                                                 列出全部 Agent
  lulubot agent update <Agent ID> [--name <名>] [--command "cmd arg1 arg2"] [--resume-command "..."] [--integration claudeCode|codex|agy|pi]
                                                                                     新增或更新自定义 Agent（内置 Agent 仅可覆盖字段）
  lulubot agent remove <Agent ID>                                                    移除自定义 Agent（内置 Agent 不可移除）
`

func runAgent(args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 || args[0] == "help" || args[0] == "-h" || args[0] == "--help" {
		_, _ = io.WriteString(stdout, agentAdminUsage)
		return exitCodeOK
	}
	sub := args[0]
	rest := args[1:]
	switch sub {
	case "list":
		return runAgentList(stdout, stderr)
	case "update":
		return runAgentUpdate(rest, stdout, stderr)
	case "remove":
		return runAgentRemove(rest, stdout, stderr)
	default:
		_, _ = fmt.Fprintf(stderr, "未知 agent 子命令：%s\n%s", sub, agentAdminUsage)
		return exitCodeErr
	}
}

func runAgentList(stdout, stderr io.Writer) int {
	snap, err := fetchSnapshot("")
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	for _, a := range snap.Agents {
		builtin := "自定义"
		if a.IsBuiltin {
			builtin = "内置"
		}
		_, _ = fmt.Fprintf(stdout, "%s  %s  [%s]  %s  %s\n", a.ID, a.Name, a.Integration, builtin, strings.Join(a.Command, " "))
	}
	return exitCodeOK
}

func runAgentUpdate(args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 {
		_, _ = io.WriteString(stderr, agentAdminUsage)
		return exitCodeErr
	}
	agentID := strings.TrimSpace(args[0])
	fs := flag.NewFlagSet("agent update", flag.ContinueOnError)
	fs.SetOutput(stderr)
	name := fs.String("name", "", "Agent 名称")
	command := fs.String("command", "", "启动命令（按空白拆分参数）")
	resumeCommand := fs.String("resume-command", "", "恢复会话命令（按空白拆分参数，传空串清空）")
	integration := fs.String("integration", "", "接入方式：claudeCode / codex / agy / pi")
	if err := fs.Parse(args[1:]); err != nil {
		return exitCodeErr
	}
	if fs.NArg() > 0 {
		_, _ = fmt.Fprintf(stderr, "不支持的多余参数：%v\n", fs.Args())
		return exitCodeErr
	}
	visited := make(map[string]bool)
	fs.Visit(func(f *flag.Flag) { visited[f.Name] = true })

	snap, err := fetchSnapshot("")
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	agent := protocol.ExternalAgent{ID: agentID}
	exists := false
	for _, a := range snap.Agents {
		if a.ID == agentID {
			agent = a
			exists = true
			break
		}
	}
	if !exists {
		if !visited["name"] || !visited["command"] || !visited["integration"] {
			_, _ = fmt.Fprintln(stderr, "新增 Agent 需要同时提供 --name、--command 和 --integration")
			return exitCodeErr
		}
		agent.IsBuiltin = false
	}
	if visited["name"] {
		if strings.TrimSpace(*name) == "" {
			_, _ = fmt.Fprintln(stderr, "名称不能为空")
			return exitCodeErr
		}
		agent.Name = strings.TrimSpace(*name)
	}
	if visited["command"] {
		fields := strings.Fields(*command)
		if len(fields) == 0 {
			_, _ = fmt.Fprintln(stderr, "启动命令不能为空")
			return exitCodeErr
		}
		agent.Command = fields
	}
	if visited["resume-command"] {
		fields := strings.Fields(*resumeCommand)
		if len(fields) == 0 {
			agent.ResumeCommand = nil
		} else {
			agent.ResumeCommand = fields
		}
	}
	if visited["integration"] {
		switch protocol.AgentIntegration(*integration) {
		case protocol.IntegrationClaudeCode, protocol.IntegrationCodex, protocol.IntegrationAgy, protocol.IntegrationPi:
			agent.Integration = protocol.AgentIntegration(*integration)
		default:
			_, _ = fmt.Fprintf(stderr, "不支持的 integration：%s（可选 claudeCode / codex / agy / pi）\n", *integration)
			return exitCodeErr
		}
	}
	if _, err := callRPC(protocol.MethodUpdateAgent, map[string]any{"agent": agent}); err != nil {
		_, _ = fmt.Fprintf(stderr, "更新 Agent 失败：%v\n", err)
		return exitCodeErr
	}
	_, _ = fmt.Fprintf(stdout, "已保存 Agent %s（%s）\n", agent.ID, agent.Name)
	return exitCodeOK
}

func runAgentRemove(args []string, stdout, stderr io.Writer) int {
	if len(args) != 1 {
		_, _ = io.WriteString(stderr, agentAdminUsage)
		return exitCodeErr
	}
	snap, err := fetchSnapshot("")
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	agent, err := resolveAgentArg(args[0], snap.Agents)
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "%v\n", err)
		return exitCodeErr
	}
	if agent.IsBuiltin {
		_, _ = fmt.Fprintf(stderr, "内置 Agent「%s」不可移除\n", agent.ID)
		return exitCodeErr
	}
	if _, err := callRPC(protocol.MethodRemoveAgent, map[string]any{"agent": agent}); err != nil {
		_, _ = fmt.Fprintf(stderr, "移除 Agent 失败：%v\n", err)
		return exitCodeErr
	}
	_, _ = fmt.Fprintf(stdout, "已移除 Agent %s（%s）\n", agent.ID, agent.Name)
	return exitCodeOK
}
