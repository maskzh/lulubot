package main

import (
	"io"
	"strings"
)

// 简单子命令帮助说明。
const (
	statusCmdUsage = `用法：
  lulubot status    查看各 Bot 运行状态
`
	tasksCmdUsage = `用法：
  lulubot tasks [Bot 名] [-n 条数]    查看最近任务与回复
`
	sendCmdUsage = `用法：
  lulubot send <Bot 名> [--] <消息>        给指定 Bot 的默认话题发送用户消息
  lulubot send --thread <话题> [--] <消息>  发送到指定开放话题
`
	mcpCmdUsage = `用法：
  lulubot mcp [serve] [--home <dir>]                               stdio MCP 代理入口
  lulubot mcp call <Bot> <工具名> [--args <JSON>]                  以指定 Bot 身份调用内置 MCP 工具
`
	hookCmdUsage = `用法：
  lulubot hook [--bot-id <id>] [--home <dir>]                 Agent 生命周期钩子上报（从 stdin 读 JSON）
  lulubot statusline [--bot-id <id>] [--home <dir>]           Claude Code 状态栏用量上报（从 stdin 读 JSON）
`
)

// cliSkillManifest 面向 Agent 的 CLI 自描述清单（lulubot --skill）。
const cliSkillManifest = `# lulubot CLI — Agent 使用说明

## 连接与输出
- 默认连接本机运行中的 lulubot server：~/.lulubot/run/server.sock（数据目录可用环境变量 LULUBOT_HOME 覆盖）。
- 成功退出码 0，失败退出码 1；正常结果写 stdout，错误写 stderr。
- 名称解析：Bot、话题、Agent、任务、定时任务、交互卡片均可用 ID、名称或唯一 ID 前缀；有歧义时改用完整 ID。

## 重要：写操作全部是「整份对象提交」，不支持增量更新
- 服务端协议层的写接口都是整份替换：updateServerSettings、updateBot、updateAgent、updateIMChannel、updateBot 等
  传入完整对象后直接覆盖落盘。缺失字段不会被保留，而是变成零值/false/空数组（等于清空原配置）。
- 因此修改任何已有对象都必须走「读取当前完整对象 → 只改目标字段 → 整份提交」，不能只发要改的字段。
- 本 CLI 的所有 update/set 命令已内置该流程（先拉 snapshot，再修改字段，再整份提交），优先直接调用 CLI 命令，
  不要自行拼装残缺参数调用底层接口。
- 并发修改采用最后写入生效（last-write-wins），同一对象不要并发改写。
- 例外：仅少数 MCP 工具（如 bot_update、schedule_update）在工具层内部做字段级合并；CLI 的
  schedule create/update 经 mcpCall 调用它们，可按需只传要改的选项。

### 整份提交类写命令一览（CLI 会自动读快照合并，调用方传完整参数即可）
- 配置：settings set <设置项> <值>（整份 ServerSettings 覆盖，未传字段保留快照值）
- Bot：bot create / update / delete / make-lead / switch-agent / reset-context / answer / permission / im set / im remove
  （Bot/Agent 对象与 IM 渠道配置从快照读取后修改整份提交）
- Agent：agent update / remove（整份 ExternalAgent 覆盖）
- 卡片：surface submit / dismiss（提交完整 BotSurface 对象）
- 任务：task retry / cancel（提交完整 DispatchTask 对象）
- 定时任务：schedule run / enable / disable / delete（提交完整 BotSchedule 对象）
- 密钥：settings secret set / clear（只写指定名称，不涉及整份配置）

## 只读命令
- lulubot status
- lulubot tasks [Bot 名] [-n 条数]
- lulubot settings [show]
- lulubot settings secret list
- lulubot bot list | bot show <Bot>
- lulubot bot im show <Bot>
- lulubot agent list
- lulubot chat history <Bot|会话ID> [--before <任务ID>] [-n 条数]
- lulubot chat search <关键词> [--conversation <Bot|会话ID>] [-n 条数]
- lulubot surface list [--bot <Bot>]
- lulubot subagent list [--bot <Bot>]
- lulubot schedule list [Bot]
- lulubot tailnet status | tailnet peers
- lulubot content list [--bot <Bot>] [--kind web|image|video]
- lulubot project list | project show <项目>
- lulubot thread list [Bot] [--project <项目>] [--all]

## 写命令
### 设置与密钥
- lulubot settings set <设置项> <值>
  设置项：enableRemoteAccess(barkPushEnabled/deepseekEnabled/magpieEnabled: true|false)、
  speechToTextProvider(deepseek|magpie)、deepseekBaseURL、magpieBaseURL。
  整份 ServerSettings 提交：CLI 先读取快照，只替换指定项，其余字段原样保留。
- lulubot settings secret set <密钥名> <值>   密钥名：DEEPSEEK_API_KEY / MAGPIE_API_KEY / BARK_PUSH_URL / BARK_ENCRYPTION_KEY
- lulubot settings secret clear <密钥名>
- lulubot settings test-bark [--url <推送地址>] [--encryption-key <密钥>]

### Bot / Agent
- lulubot bot create --agent <Agent> [--lead]
- lulubot bot update <Bot> [--name <名>] [--summary <摘要>] [--avatar <头像>] [--model <模型>] [--effort <等级>] [--disabled-tool-groups a,b]
  整份 Bot 提交：CLI 从快照读完整 Bot，修改传入字段后整份提交。
- lulubot bot delete <Bot> [--purge-data]        主助手不可删除
- lulubot bot make-lead <Bot>
- lulubot bot switch-agent <Bot> <Agent>          会重置该 Bot 会话上下文
- lulubot bot reset-context <Bot>
- lulubot bot answer <Bot> <文本>                 回答阻塞提问
- lulubot bot permission <Bot> allow|deny         响应权限确认
- lulubot bot export <Bot> [-o <文件>] ...        离线导出归档（本地数据目录）
- lulubot bot import <归档> [--mode restore|overwrite|clone] ...  离线导入归档
- lulubot bot im set <Bot> [--id <渠道ID>] [--platform feishu] [--app-id <id>] [--app-secret <secret>] [--domain feishu|lark]
                           [--enabled=false] [--chat-scope <scope>] [--show-in-desktop=false] [--receive-images=false]
  整份 IMChannelConfig 提交：CLI 先读取快照中已有渠道，未传字段保留原值。
- lulubot bot im remove <Bot> [--id <渠道ID>]
- lulubot bot im test <Bot> [--id <渠道ID>]       测试 IM 渠道凭据连通性
- lulubot bot refresh-usage <Bot>                 刷新 Bot 配额用量
- lulubot agent update <Agent ID> [--name <名>] [--command "cmd args"] [--resume-command "..."] [--integration claudeCode|codex|agy|pi]
- lulubot agent remove <Agent ID>                 内置 Agent 不可移除

### 会话 / 任务 / 卡片 / 子代理
- lulubot send <Bot 名> <消息>
- lulubot send --thread <话题> [--] <消息>
- lulubot task retry <任务ID> | task cancel <任务ID>
- lulubot chat stop <会话ID>
- lulubot chat read <Bot|会话ID> [--at <RFC3339时间>]
- lulubot chat unread <Bot|会话ID>
- lulubot chat pin <会话ID> | chat unpin <会话ID>
- lulubot chat open-rex <Bot>
- lulubot surface submit <卡片ID> <动作名> [--data JSON] [--context JSON]
- lulubot surface dismiss <卡片ID>
- lulubot subagent stop <子代理名称>

### 项目与话题
- lulubot project create --name <名> [--dir <目录>] [--lead <Bot>]
- lulubot project update <项目> [--name <名>] [--dir <目录>] [--clear-dir] [--lead <Bot>]
- lulubot project invite <项目> <Bot> | remove-member <项目> <Bot>
- lulubot project archive <项目> [--yes]          不带 --yes 只做预检并返回阻塞项
- lulubot thread create <Bot> [--title <标题>] [--project <项目>] [--target-dir <目录>]
- lulubot thread list 默认只列用户可见话题，--all 包含定时任务 / 派单等系统后台话题
- lulubot thread rename <话题> <新标题>
- lulubot thread close <话题>

### 定时任务
- lulubot schedule create <Bot> --name <名> --prompt <内容> (--cron <expr> | --in <秒> | --at <时间>)
                                [--session-mode isolated|main] [--max-runs N] [--rotate-runs N] [--delivery-thread <话题>]
  经 MCP schedule_create 创建，属于字段级增量语义（只传本次字段）；--delivery-thread 指定主动 post 的投递目标话题，仅 --session-mode isolated 支持。
- lulubot schedule update <任务ID或名称> [--name <名>] [--prompt <内容>] [--cron <expr>] [--at <时间>]
                                [--enable | --disable] [--max-runs N] [--rotate-runs N]
                                [--delivery-thread <话题> | --clear-delivery-thread]
  经 MCP schedule_update 修改，只更新传入字段；--delivery-thread 仅 isolated 任务支持，--clear-delivery-thread 恢复默认投递到 Bot 默认话题。
- lulubot schedule run <任务ID或名称>
- lulubot schedule enable <任务ID或名称> | schedule disable <任务ID或名称>
- lulubot schedule delete <任务ID或名称>

### Tailnet / 生成内容 / 服务
- lulubot tailnet logout
- lulubot content delete <生成内容 ID>
- lulubot reload                     从磁盘重读服务端状态
- lulubot refresh                    刷新所有 Bot 运行状态
- lulubot stop [--shutdown]          停止服务（默认仅退出当前进程，--shutdown 彻底停托管运行时）
- lulubot transcribe <音频文件>      调用服务端语音转文字
- lulubot mcp call <Bot> <工具名> [--args <JSON>]   以指定 Bot 身份调用内置 MCP 工具
- lulubot server [--listen host:port] [--token <token>] [--mcp-port <port>] [--tailnet] [--tailnet-hostname <name>]  启动后台服务
- lulubot hook / lulubot statusline  外部 Agent 钩子与状态栏上报（内部使用）

## 帮助
- lulubot --help | lulubot help        查看命令总览
- lulubot <命令> --help                查看该命令/子命令组用法
- lulubot --skill                      输出本说明
`

func isHelpArg(s string) bool {
	return s == "help" || s == "-h" || s == "--help"
}

func hasHelpFlag(args []string) bool {
	for _, a := range args {
		if a == "-h" || a == "--help" {
			return true
		}
	}
	return false
}

// printCommandHelp 统一处理各命令及子命令的 -h / --help，返回 true 表示已输出帮助。
func printCommandHelp(cmd string, args []string, stdout io.Writer) bool {
	if len(args) == 0 {
		return false
	}
	switch cmd {
	case "send":
		// 仅无消息内容时把 help 视作帮助，避免把 "--help" 当成消息发给 Bot
		if len(args) == 1 && isHelpArg(args[0]) {
			_, _ = io.WriteString(stdout, sendCmdUsage)
			return true
		}
		return false
	case "bot":
		if args[0] == "answer" {
			if len(args) == 2 && isHelpArg(args[1]) {
				_, _ = io.WriteString(stdout, botCmdUsage)
				return true
			}
			return false
		}
	}
	if args[0] == "help" || isHelpArg(args[0]) || hasHelpFlag(args) {
		_, _ = io.WriteString(stdout, cliUsageFor(cmd))
		return true
	}
	return false
}

func cliUsageFor(cmd string) string {
	switch cmd {
	case "status":
		return statusCmdUsage
	case "tasks":
		return tasksCmdUsage
	case "send":
		return sendCmdUsage
	case "settings":
		return settingsCmdUsage
	case "bot":
		return botCmdUsage
	case "agent":
		return agentAdminUsage
	case "task", "chat", "surface", "subagent":
		return sessionCmdUsage
	case "schedule":
		return scheduleCmdUsage
	case "tailnet":
		return tailnetCmdUsage
	case "content":
		return contentCmdUsage
	case "project":
		return projectCmdUsage
	case "thread":
		return threadCmdUsage
	case "store":
		return storeCmdUsage
	case "reload", "refresh", "stop", "transcribe":
		return serviceCmdUsage
	case "mcp":
		return mcpCmdUsage
	case "hook", "statusline":
		return hookCmdUsage
	default:
		return cliUsage
	}
}

func isSkillFlag(s string) bool {
	return strings.TrimSpace(s) == "--skill"
}
