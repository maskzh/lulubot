package engine

import (
	"context"
	"encoding/json"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"strings"

	"github.com/maskzh/lulubot/server/internal/adapter"
	"github.com/maskzh/lulubot/server/internal/mcp"
	"github.com/maskzh/lulubot/server/internal/protocol"
	rt "github.com/maskzh/lulubot/server/internal/runtime"
)

// MCP 子代理工具约束常量。
const (
	// minSubagentWaitSeconds subagent_wait 允许的最小超时秒数。
	minSubagentWaitSeconds = 5
	// maxSubagentWaitSeconds subagent_wait 允许的最大超时秒数。
	maxSubagentWaitSeconds = 600
	// maxSubagentWaitTailLines subagent_wait 允许的最大尾部行数。
	maxSubagentWaitTailLines = 200
	// maxSubagentReadLines subagent_read 允许的最大读取行数。
	maxSubagentReadLines = 500
	// maxMultiSubagentTailCount 未传 id 时最多附带尾部输出的子代理个数。
	maxMultiSubagentTailCount = 3
	// maxMultiSubagentTailLines 未传 id 时单个子代理最多附带的尾部行数。
	maxMultiSubagentTailLines = 40
)

// --- 子代理 MCP 工具（subagent_*） ---

func (b *engineMCPBackend) SubagentStart(ctx context.Context, caller mcp.Caller, params mcp.SubagentStartParams) (string, error) {
	if err := b.validateCaller(caller); err != nil {
		return "", err
	}
	if b.eng.runtime == nil {
		return "", mcp.ToolError{Message: "未配置 herdr 运行时"}
	}
	trimmedTask := strings.TrimSpace(params.Task)
	if trimmedTask == "" {
		return "", mcp.ToolError{Message: "task 不能为空"}
	}
	resolvedCWD, err := resolveSubagentDir(params.CWD)
	if err != nil {
		return "", mcp.ToolError{Message: err.Error()}
	}
	agent, err := b.resolveSubagentAgent(caller.Bot, params.AgentID)
	if err != nil {
		return "", err
	}
	if exe := agent.ExecutableName(); exe != "" && !b.eng.isAgentInstalledRechecked(ctx, exe) {
		return "", mcp.ToolError{Message: fmt.Sprintf("本机未安装 %s", agent.Name)}
	}

	label := ""
	if params.Name != nil {
		label = *params.Name
	}
	model, effort := resolveSubagentModelAndEffort(caller.Bot, agent, params)
	termName := rt.MakeSubagentTerminalName(label, "")
	launchCmd := adapter.Wrap(adapter.SubagentLaunchCommand(agent, resolvedCWD, adapter.SubagentLaunchOptions{Model: model, Effort: effort}), "")
	var asyncBoardRoot, asyncParentID, deliverablePath, launchID string
	if params.Async {
		var resolveErr error
		asyncBoardRoot, asyncParentID, resolveErr = b.eng.resolveAsyncSubagentBoardRoot(caller.Bot, caller.ThreadID, termName, params.TaskID)
		if resolveErr != nil {
			return "", mcp.ToolError{Message: resolveErr.Error()}
		}
		deliverablePath = b.eng.store.SubagentDeliverablePath(asyncBoardRoot, termName)
		if deliverablePath == "" {
			return "", mcp.ToolError{Message: fmt.Sprintf("无效的协作板根任务 ID 或子代理终端名：%s", termName)}
		}
		if err := b.eng.store.EnsureBoardDir(asyncBoardRoot); err != nil {
			return "", mcp.ToolError{Message: fmt.Sprintf("创建协作板目录失败：%v", err)}
		}
		if err := b.eng.store.EnsureSubagentDeliverableDir(asyncBoardRoot); err != nil {
			return "", mcp.ToolError{Message: fmt.Sprintf("创建交付文件目录失败：%v", err)}
		}
		// 先持久化登记执行意图再启动终端，写盘失败则不得启动终端
		launchID, err = b.eng.registerAsyncSubagentWatch(caller.Bot, caller.ThreadID, caller.TerminalName, termName, agent.ID, resolvedCWD, asyncBoardRoot, asyncParentID, deliverablePath)
		if err != nil {
			return "", mcp.ToolError{Message: err.Error()}
		}
	}
	if err := b.eng.runtime.StartSubagent(ctx, termName, resolvedCWD, caller.TerminalName, agent.ID, launchCmd, adapter.StartupTrustPromptFor(agent.Integration)); err != nil {
		// 尚未尝试 run（如启动前清理失败/同名活跃占用）：本次未创建终端，不得按名 kill 其他任务
		if rt.IsSubagentRunNotAttempted(err) {
			if params.Async {
				if _, rbErr := b.eng.rollbackAsyncSubagentWatch(asyncBoardRoot, termName, launchID); rbErr != nil {
					b.eng.spawn(func(ctx context.Context) { b.eng.refreshSubagents(ctx) })
					return "", mcp.ToolError{Message: fmt.Sprintf("%v；回滚启动登记失败：%v", err, rbErr)}
				}
			}
			b.eng.spawn(func(ctx context.Context) { b.eng.refreshSubagents(ctx) })
			return "", mcp.ToolError{Message: err.Error()}
		}
		// run 结果未知（如超时）并不证明终端未创建：确认本次归属并持久化停止意图后清理
		var cleanupErr error
		if params.Async {
			cleanupErr = b.eng.cleanupFailedAsyncStart(ctx, asyncBoardRoot, termName, launchID)
		} else if b.eng.confirmSubagentOwnership(ctx, termName, caller.TerminalName, agent.ID, resolvedCWD) {
			cleanupErr = b.eng.stopSubagentWithBoundedContext(ctx, termName)
			if cleanupErr != nil {
				log.Printf("[subagent] 清理未能确认启动的子代理 %s 失败：%v", termName, cleanupErr)
			}
		} else {
			cleanupErr = fmt.Errorf("无法确认子代理终端归属，未执行清理")
		}
		b.eng.spawn(func(ctx context.Context) { b.eng.refreshSubagents(ctx) })
		if cleanupErr != nil {
			return "", mcp.ToolError{Message: fmt.Sprintf("%v；清理未确认启动的子代理失败：%v", err, cleanupErr)}
		}
		return "", mcp.ToolError{Message: err.Error()}
	}
	initialTask := appendSubagentDeliverableHint(trimmedTask, deliverablePath)
	initialTurn, err := b.eng.runtime.DispatchInitialTask(ctx, termName, initialTask, resolvedCWD, termName)
	if err != nil {
		// 终端已启动但首条任务投递失败：确认本次归属后先停止终端并确认消失，再回滚/保留待停登记
		var cleanupErr error
		if params.Async {
			cleanupErr = b.eng.cleanupFailedAsyncStart(ctx, asyncBoardRoot, termName, launchID)
		} else if b.eng.confirmSubagentOwnership(ctx, termName, caller.TerminalName, agent.ID, resolvedCWD) {
			cleanupErr = b.eng.stopSubagentWithBoundedContext(ctx, termName)
			if cleanupErr != nil {
				log.Printf("[subagent] 清理未能确认启动的子代理 %s 失败：%v", termName, cleanupErr)
			}
		} else {
			cleanupErr = fmt.Errorf("无法确认子代理终端归属，未执行清理")
		}
		b.eng.spawn(func(ctx context.Context) { b.eng.refreshSubagents(ctx) })
		if cleanupErr != nil {
			return "", mcp.ToolError{Message: fmt.Sprintf("%v；清理已启动子代理失败：%v", err, cleanupErr)}
		}
		return "", mcp.ToolError{Message: err.Error()}
	}
	// 终端已启动并投递首条任务，返回前同步登记判活，覆盖到下一次 refreshSubagents 观测之间的窗口
	b.eng.registerStartedSubagent(caller.ThreadID, termName)
	if params.Async {
		if err := b.eng.recordAsyncSubagentDispatch(caller.Bot, caller.ThreadID, caller.TerminalName, termName, agent.ID, resolvedCWD, trimmedTask, asyncBoardRoot, asyncParentID); err != nil {
			b.eng.spawn(func(ctx context.Context) { b.eng.refreshSubagents(ctx) })
			return "", mcp.ToolError{Message: fmt.Sprintf("子代理已启动并投递首条任务，但写入派发日志失败（已保留启动登记待对账恢复）：%v", err)}
		}
		if updated, err := b.eng.markAsyncSubagentStarted(asyncBoardRoot, termName, launchID, initialTurn); err != nil || !updated {
			b.eng.spawn(func(ctx context.Context) { b.eng.refreshSubagents(ctx) })
			if err != nil {
				return "", mcp.ToolError{Message: fmt.Sprintf("子代理已启动并投递首条任务，但更新启动登记失败（已保留启动登记待对账恢复）：%v", err)}
			}
			return "", mcp.ToolError{Message: "子代理已启动并投递首条任务，但启动登记未能转正（可能已被并发停止），请确认子代理状态"}
		}
	}
	b.eng.spawn(func(ctx context.Context) {
		b.eng.refreshSubagents(ctx)
	})
	baseReply := formatSubagentStartReply(termName, agent, model, effort, resolvedCWD)
	if asyncBoardRoot != "" {
		return baseReply + fmt.Sprintf("\n\n已开启异步托管（关联共享板 `%s`）：若无需先向用户回复，可直接结束本轮静默等待；子代理完成本轮、进入阻塞或退出时会自动写入共享板并唤醒你。", asyncBoardRoot), nil
	}
	return baseReply, nil
}

// appendSubagentDeliverableHint 在异步子代理初始任务末尾附加可选交付文件提示。
func appendSubagentDeliverableHint(task, deliverablePath string) string {
	if deliverablePath == "" {
		return task
	}
	return task + "\n\n" + fmt.Sprintf(subagentDeliverableHintFormat, deliverablePath)
}

// resolveSubagentModelAndEffort 解析子代理最终使用的 model 与 effort：
// 未显式指定且目标 Agent 与父 Bot 相同时默认继承父 Bot 配置；跨 Agent 不误继承；不支持 effort 的 Agent 自动忽略。
func resolveSubagentModelAndEffort(caller protocol.Bot, target protocol.ExternalAgent, params mcp.SubagentStartParams) (string, string) {
	sameAgent := target.ID == caller.AgentID
	model := ""
	if params.Model != nil && strings.TrimSpace(*params.Model) != "" {
		model = strings.TrimSpace(*params.Model)
	} else if sameAgent && caller.Model != nil {
		model = strings.TrimSpace(*caller.Model)
	}
	effort := ""
	if adapter.SupportsEffort(target.Integration) {
		if params.Effort != nil && strings.TrimSpace(*params.Effort) != "" {
			effort = strings.TrimSpace(*params.Effort)
		} else if sameAgent && caller.Effort != nil {
			effort = strings.TrimSpace(*caller.Effort)
		}
	}
	return model, effort
}

// formatSubagentStartReply 生成 subagent_start 成功启动后的摘要文本（回显 model 与 effort）。
func formatSubagentStartReply(termName string, agent protocol.ExternalAgent, model, effort, resolvedCWD string) string {
	modelDisplay := model
	if modelDisplay == "" {
		modelDisplay = "默认"
	}
	effortDisplay := effort
	if !adapter.SupportsEffort(agent.Integration) {
		effortDisplay = "无（由模型决定）"
	} else if effortDisplay == "" {
		effortDisplay = "默认"
	}
	return fmt.Sprintf("已启动子代理：\n- id: %s\n- agent: %s (%s)\n- model: %s\n- effort: %s\n- cwd: %s\n- status: 运行中（已投递初始任务）\n\n接下来可用 `subagent_wait` 等待完成或阻塞并获取输出，`subagent_send` 追问或纠偏，完成后调用 `subagent_stop` 清理。", termName, agent.Name, agent.ID, modelDisplay, effortDisplay, resolvedCWD)
}

func (b *engineMCPBackend) SubagentModels(ctx context.Context, caller mcp.Caller, agentID string) (string, error) {
	trimmed := strings.TrimSpace(agentID)
	if trimmed == "" {
		return "", mcp.ToolError{Message: "agent 不能为空"}
	}
	agent, err := b.resolveSubagentAgent(caller.Bot, &trimmed)
	if err != nil {
		return "", err
	}
	if exe := agent.ExecutableName(); exe != "" && !b.eng.isAgentInstalledRechecked(ctx, exe) {
		return "", mcp.ToolError{Message: fmt.Sprintf("本机未安装 %s", agent.Name)}
	}
	var models []protocol.AgentModelOption
	b.eng.doSync(func() {
		models = append([]protocol.AgentModelOption(nil), b.eng.agentModels[agent.ID]...)
	})
	return formatSubagentModelsReply(agent, models), nil
}

// formatSubagentModelsReply 格式化单个外部 Agent 的可用模型与 effort 档位说明。
func formatSubagentModelsReply(agent protocol.ExternalAgent, models []protocol.AgentModelOption) string {
	var lines []string
	lines = append(lines, fmt.Sprintf("Agent: %s (%s)", agent.Name, agent.ID))
	efforts := adapter.SupportedEfforts(agent.Integration)
	if len(efforts) > 0 {
		lines = append(lines, fmt.Sprintf("支持 effort: %s", strings.Join(efforts, ", ")))
	} else {
		lines = append(lines, "支持 effort: 无（模型 ID 已自带等级）")
	}
	if len(models) == 0 {
		lines = append(lines, "可用模型: 暂未探测到模型列表（可留空使用默认模型，或直接传 CLI 支持的模型 ID）")
	} else {
		lines = append(lines, "可用模型:")
		for _, entry := range models {
			id := strings.TrimSpace(entry.ID)
			if id == "" {
				continue
			}
			label := strings.TrimSpace(entry.Label)
			if label == "" || label == id {
				lines = append(lines, "- "+id)
			} else if strings.HasPrefix(label, id+" (") {
				lines = append(lines, "- "+label)
			} else {
				lines = append(lines, fmt.Sprintf("- %s (%s)", id, label))
			}
		}
	}
	return strings.Join(lines, "\n")
}

func (b *engineMCPBackend) SubagentList(ctx context.Context, caller mcp.Caller, includeFinished bool) (string, error) {
	if b.eng.runtime == nil {
		return fmt.Sprintf("当前没有由「%s」启动的子代理。", caller.Bot.Name), nil
	}
	items := b.eng.runtime.ListSubagents(ctx, caller.TerminalName, includeFinished)
	if len(items) == 0 {
		return fmt.Sprintf("当前没有由「%s」启动的子代理。", caller.Bot.Name), nil
	}
	lines := make([]string, len(items))
	for i, item := range items {
		lines[i] = formatSubagentSummaryLine(item)
	}
	return strings.Join(lines, "\n"), nil
}

func (b *engineMCPBackend) SubagentWait(ctx context.Context, caller mcp.Caller, params mcp.SubagentWaitParams) (string, error) {
	if b.eng.runtime == nil {
		return "", mcp.ToolError{Message: "未配置 herdr 运行时"}
	}
	timeoutSec := clampRange(params.TimeoutSeconds, minSubagentWaitSeconds, maxSubagentWaitSeconds)
	tailLines := clampRange(params.TailLines, 0, maxSubagentWaitTailLines)

	if params.ID != nil && strings.TrimSpace(*params.ID) != "" {
		id := strings.TrimSpace(*params.ID)
		if _, err := b.verifySubagentOwnership(ctx, caller, id); err != nil {
			return "", err
		}
		rawWait, err := b.eng.runtime.WaitTerminal(ctx, id, timeoutSec)
		if err != nil {
			return "", mcp.ToolError{Message: err.Error()}
		}
		reason := extractWaitReason(rawWait)
		info := b.eng.runtime.GetSubagentInfo(ctx, id)
		var parts []string
		if info != nil {
			parts = append(parts, formatSubagentSummaryLine(*info))
		} else {
			parts = append(parts, "- "+id)
		}
		if reason != "" {
			parts = append(parts, "等待返回原因："+reason)
		}
		if info != nil && info.Status.Blocked != nil {
			msg := "等待输入或授权"
			if info.Status.Blocked.Message != nil && *info.Status.Blocked.Message != "" {
				msg = *info.Status.Blocked.Message
			}
			parts = append(parts, fmt.Sprintf("阻塞提示（%s）：%s", info.Status.Blocked.Kind, msg))
		}
		if tailLines > 0 {
			if out := strings.TrimSpace(b.eng.runtime.ReadTerminalOutput(ctx, id, tailLines)); out != "" {
				parts = append(parts, fmt.Sprintf("最近输出（末尾 %d 行）：\n```\n%s\n```", tailLines, out))
			}
		}
		return strings.Join(parts, "\n\n"), nil
	}

	owned := b.eng.runtime.ListSubagents(ctx, caller.TerminalName, false)
	if len(owned) == 0 {
		return "当前没有运行中的子代理。", nil
	}
	mode := "any"
	if params.Mode == "all" {
		mode = "all"
	}
	rawWait, err := b.eng.runtime.WaitChildren(ctx, caller.TerminalName, mode, timeoutSec)
	if err != nil {
		return "", mcp.ToolError{Message: err.Error()}
	}
	reason := extractWaitReason(rawWait)
	updated := b.eng.runtime.ListSubagents(ctx, caller.TerminalName, true)

	var sections []string
	if reason != "" {
		sections = append(sections, fmt.Sprintf("等待模式：%s · 返回原因：%s", mode, reason))
	}
	lines := make([]string, len(updated))
	for i, item := range updated {
		lines[i] = formatSubagentSummaryLine(item)
	}
	sections = append(sections, strings.Join(lines, "\n"))

	if tailLines > 0 {
		count := 0
		perLines := min(tailLines, maxMultiSubagentTailLines)
		for _, item := range updated {
			if count >= maxMultiSubagentTailCount {
				break
			}
			if item.IsLive && item.Status.State == protocol.BotStateWorking {
				continue
			}
			if out := strings.TrimSpace(b.eng.runtime.ReadTerminalOutput(ctx, item.Name, perLines)); out != "" {
				sections = append(sections, fmt.Sprintf("[%s] 最近输出：\n```\n%s\n```", item.Name, out))
				count++
			}
		}
	}
	return strings.Join(sections, "\n\n"), nil
}

func (b *engineMCPBackend) SubagentRead(ctx context.Context, caller mcp.Caller, id string, lines int) (string, error) {
	if b.eng.runtime == nil {
		return "", mcp.ToolError{Message: "未配置 herdr 运行时"}
	}
	trimmedID := strings.TrimSpace(id)
	owned, err := b.verifySubagentOwnership(ctx, caller, trimmedID)
	if err != nil {
		return "", err
	}
	info := owned
	if latest := b.eng.runtime.GetSubagentInfo(ctx, trimmedID); latest != nil {
		info = *latest
	}
	clamped := clampRange(lines, 0, maxSubagentReadLines)
	out := strings.TrimSpace(b.eng.runtime.ReadTerminalOutput(ctx, trimmedID, clamped))
	if out == "" {
		return formatSubagentSummaryLine(info) + "\n\n（暂无终端输出）", nil
	}
	return formatSubagentSummaryLine(info) + "\n\n```\n" + out + "\n```", nil
}

func (b *engineMCPBackend) SubagentSend(ctx context.Context, caller mcp.Caller, id, message string, force bool) (string, error) {
	if err := b.validateCaller(caller); err != nil {
		return "", err
	}
	if b.eng.runtime == nil {
		return "", mcp.ToolError{Message: "未配置 herdr 运行时"}
	}
	trimmedID := strings.TrimSpace(id)
	trimmedMsg := strings.TrimSpace(message)
	if trimmedMsg == "" {
		return "", mcp.ToolError{Message: "message 不能为空"}
	}
	owned, err := b.verifySubagentOwnership(ctx, caller, trimmedID)
	if err != nil {
		return "", err
	}
	if !owned.IsLive {
		return "", mcp.ToolError{Message: fmt.Sprintf("子代理「%s」已结束运行，无法继续发送消息", trimmedID)}
	}
	lock := b.eng.terminalOpMutex(trimmedID)
	lock.Lock()
	defer lock.Unlock()
	curTurn := subagentEffectiveTurn(owned)
	if latest := b.eng.runtime.GetSubagentInfo(ctx, trimmedID); latest != nil {
		curTurn = max(curTurn, subagentEffectiveTurn(*latest))
	}
	if ref, watched, watchErr := b.eng.findWatchedSubagent(trimmedID); watchErr != nil {
		return "", mcp.ToolError{Message: watchErr.Error()}
	} else if watched && ref.Watch.PendingSend != nil {
		cleared, sent, resolveErr := b.eng.resolveSubagentPendingSend(ctx, trimmedID, ref, force)
		if resolveErr != nil {
			return "", mcp.ToolError{Message: resolveErr.Error()}
		}
		if cleared && sent {
			return "", mcp.ToolError{Message: fmt.Sprintf("子代理「%s」上次未决发送经确认已送达，请等待其完成本轮后再发送，避免重复投递", trimmedID)}
		}
	}
	rootID, token, seq, managed, prepErr := b.eng.prepareSubagentSendTx(caller.Bot.ID, caller.ThreadID, trimmedID, trimmedMsg, curTurn, force)
	if prepErr != nil {
		return "", mcp.ToolError{Message: prepErr.Error()}
	}
	if !managed {
		if err := b.eng.runtime.DispatchToTerminal(ctx, trimmedID, trimmedMsg, owned.CWD, force); err != nil {
			return "", mcp.ToolError{Message: err.Error()}
		}
		return fmt.Sprintf("已发送给子代理「%s」。可用 `subagent_wait` 等待它完成本轮。", trimmedID), nil
	}
	sendMsg := trimmedMsg + "\n\n<!-- lulubot send=\"" + token + "\" -->"
	if err := b.eng.runtime.DispatchToTerminal(ctx, trimmedID, sendMsg, owned.CWD, force); err != nil {
		if rbErr := b.eng.rollbackSubagentSendTx(rootID, trimmedID, "", seq, token); rbErr != nil {
			return "", mcp.ToolError{Message: fmt.Sprintf("%v；回滚发送前登记失败：%v", err, rbErr)}
		}
		return "", mcp.ToolError{Message: err.Error()}
	}
	if cErr := b.eng.confirmSubagentSendTx(rootID, trimmedID, "", seq, token); cErr != nil {
		log.Printf("[subagent] 确认子代理 %s 发送登记失败，保留未决记录供恢复：%v", trimmedID, cErr)
	}
	return fmt.Sprintf("已发送给子代理「%s」。可用 `subagent_wait` 等待它完成本轮。", trimmedID), nil
}

func (b *engineMCPBackend) SubagentInterrupt(ctx context.Context, caller mcp.Caller, id string) (string, error) {
	if err := b.validateCaller(caller); err != nil {
		return "", err
	}
	if b.eng.runtime == nil {
		return "", mcp.ToolError{Message: "未配置 herdr 运行时"}
	}
	trimmedID := strings.TrimSpace(id)
	owned, err := b.verifySubagentOwnership(ctx, caller, trimmedID)
	if err != nil {
		return "", err
	}
	if !owned.IsLive {
		return "", mcp.ToolError{Message: fmt.Sprintf("子代理「%s」已结束运行，无法继续发送消息", trimmedID)}
	}
	if err := b.eng.runtime.InterruptTerminal(ctx, trimmedID, 3); err != nil {
		return "", mcp.ToolError{Message: err.Error()}
	}
	return fmt.Sprintf("已向子代理「%s」发送停止中断信号（会话保留，可继续发送新指令或停止清理）。", trimmedID), nil
}

func (b *engineMCPBackend) SubagentStop(ctx context.Context, caller mcp.Caller, id string) (string, error) {
	if err := b.validateCaller(caller); err != nil {
		return "", err
	}
	if b.eng.runtime == nil {
		return "", mcp.ToolError{Message: "未配置 herdr 运行时"}
	}
	trimmedID := strings.TrimSpace(id)
	if _, err := b.verifySubagentOwnership(ctx, caller, trimmedID); err != nil {
		return "", err
	}
	if err := b.eng.stopSubagentTerminal(ctx, trimmedID); err != nil {
		return "", mcp.ToolError{Message: fmt.Sprintf("停止子代理「%s」失败：%v", trimmedID, err)}
	}
	b.eng.spawn(func(ctx context.Context) {
		b.eng.refreshSubagents(ctx)
	})
	return fmt.Sprintf("已停止并清理子代理「%s」。", trimmedID), nil
}

func (b *engineMCPBackend) verifySubagentOwnership(ctx context.Context, caller mcp.Caller, id string) (protocol.SubagentTerminalInfo, error) {
	owned := b.eng.runtime.ListSubagents(ctx, caller.TerminalName, true)
	for _, item := range owned {
		if item.Name == id {
			return item, nil
		}
	}
	return protocol.SubagentTerminalInfo{}, mcp.ToolError{Message: fmt.Sprintf("未找到由当前 Bot 启动的子代理「%s」，请先用 subagent_list 查看", id)}
}

func (b *engineMCPBackend) resolveSubagentAgent(caller protocol.Bot, requestedID *string) (protocol.ExternalAgent, error) {
	agents := b.eng.store.LoadAgents()
	targetID := caller.AgentID
	if requestedID != nil && strings.TrimSpace(*requestedID) != "" {
		targetID = strings.TrimSpace(*requestedID)
	}
	for _, ag := range agents {
		if strings.EqualFold(ag.ID, targetID) || strings.EqualFold(ag.Name, targetID) {
			return ag, nil
		}
	}
	var installed []string
	for _, ag := range agents {
		if exe := ag.ExecutableName(); exe == "" || b.eng.agentInstalledLookup(exe) {
			installed = append(installed, ag.ID)
		}
	}
	if len(installed) > 0 {
		return protocol.ExternalAgent{}, mcp.ToolError{Message: fmt.Sprintf("未找到外部 Agent「%s」；可选：%s", targetID, strings.Join(installed, "、"))}
	}
	return protocol.ExternalAgent{}, mcp.ToolError{Message: fmt.Sprintf("未找到外部 Agent「%s」", targetID)}
}

func resolveSubagentDir(raw string) (string, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return "", fmt.Errorf("工作目录不存在或不是文件夹：%s", raw)
	}
	norm := filepath.Clean(expandHomePath(trimmed))
	info, err := os.Stat(norm)
	if err != nil || !info.IsDir() {
		return "", fmt.Errorf("工作目录不存在或不是文件夹：%s", norm)
	}
	return norm, nil
}

func formatSubagentSummaryLine(info protocol.SubagentTerminalInfo) string {
	var stateLabel string
	if !info.IsLive {
		var details []string
		if info.Reason != nil && *info.Reason != "" {
			details = append(details, *info.Reason)
		} else if info.Status.ExitReason != nil && *info.Status.ExitReason != "" {
			details = append(details, *info.Status.ExitReason)
		}
		if info.Status.ExitCode != nil {
			details = append(details, fmt.Sprintf("code=%d", *info.Status.ExitCode))
		}
		if len(details) == 0 {
			stateLabel = "已退出"
		} else {
			stateLabel = fmt.Sprintf("已退出(%s)", strings.Join(details, ", "))
		}
	} else {
		switch info.Status.State {
		case protocol.BotStateWorking:
			if info.Status.Message != nil && *info.Status.Message != "" {
				stateLabel = "处理中：" + *info.Status.Message
			} else if info.Status.ForegroundCommand != nil && *info.Status.ForegroundCommand != "" {
				stateLabel = "处理中：正在执行 " + *info.Status.ForegroundCommand
			} else {
				stateLabel = "处理中"
			}
		case protocol.BotStateBlocked:
			if info.Status.Blocked != nil && info.Status.Blocked.Message != nil && *info.Status.Blocked.Message != "" {
				stateLabel = "等待处理：" + *info.Status.Blocked.Message
			} else {
				stateLabel = "等待处理"
			}
		case protocol.BotStateIdle:
			if info.Status.ErrorMessage != nil && *info.Status.ErrorMessage != "" {
				stateLabel = "出错：" + *info.Status.ErrorMessage
			} else if (info.Status.Turn != nil && *info.Status.Turn > 0) || (info.Turn != nil && *info.Turn > 0) || info.Elapsed != nil {
				stateLabel = "空闲（已完成本轮）"
			} else {
				stateLabel = "启动中…"
			}
		case protocol.BotStateRunning:
			if info.Status.ForegroundCommand != nil && *info.Status.ForegroundCommand != "" {
				stateLabel = fmt.Sprintf("运行中（%s）", *info.Status.ForegroundCommand)
			} else {
				stateLabel = "运行中"
			}
		default:
			stateLabel = "已退出"
		}
	}
	return fmt.Sprintf("- %s（%s · %s）cwd: %s", info.Name, info.AgentID, stateLabel, info.CWD)
}

func extractWaitReason(raw string) string {
	var obj map[string]any
	if err := json.Unmarshal([]byte(raw), &obj); err != nil {
		return ""
	}
	r, _ := obj["reason"].(string)
	return r
}

func clampRange(v, low, high int) int {
	if v < low {
		return low
	}
	if v > high {
		return high
	}
	return v
}
