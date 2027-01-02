package adapter

import (
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"

	"github.com/maskzh/lulubot/server/internal/memory"
	"github.com/maskzh/lulubot/server/internal/protocol"
	"github.com/maskzh/lulubot/server/internal/store"
	"github.com/maskzh/lulubot/server/internal/util"
)

// 指令文件与托管块常量。
const (
	// InstructionsOverrideFileName 本机共享目录下覆盖默认指令模板的文件名。
	InstructionsOverrideFileName = "bot-instructions.md"
	// ManagedBlockStart 工作区指令文件中 LuluBot 托管块的起始标记。
	ManagedBlockStart = "<!-- lulubot:begin -->"
	// ManagedBlockEnd 工作区指令文件中 LuluBot 托管块的结束标记。
	ManagedBlockEnd = "<!-- lulubot:end -->"
	// DefaultInstructionsFileName 各 Agent 默认统一读取的工作区指令文件名。
	DefaultInstructionsFileName = "AGENTS.md"
	// ClaudeInstructionsFileName Claude Code 专属指令文件名。
	ClaudeInstructionsFileName = "CLAUDE.md"
	// ProjectContextFileName 项目顶层上下文说明文件名（文件真实存在时才输出指针）。
	ProjectContextFileName = "CONTEXT.md"
	// defaultSharedWorkspacePlaceholder 未显式指定共享目录时的占位路径。
	defaultSharedWorkspacePlaceholder = "~/.lulubot/bots/" + store.BotsSharedDirName
)

// DefaultInstructionsTemplate Bot 工作区 AGENTS.md 托管块默认运行约定模板（与 Swift BotInstructions 对齐）。
const DefaultInstructionsTemplate = `# LuluBot 运行约定

- **Bot 名称**：{{bot_name}}
- **收到的消息**：每条消息都包在 ` + "`<lulubot task=\"<id>\" from=\"<来源>\" kind=\"<类型>\">…</lulubot>`" + ` 里（没有的属性不写），标签内是正文。
  - 正文前可能带：` + "`<attachment kind=\"image|file|video|audio|url\" name=\"…\" path=\"…\"/>`" + `（附件或截图，` + "`path`" + ` 是本机绝对路径或链接，按需直接读取）、` + "`<quote from=\"reply|user\">…</quote>`" + `（用户引用的历史消息原文）、` + "`<selection app=\"…\" window=\"…\"/>`" + `（正文里划词内容的来源；原文超长时正文是截断版，标签里是全文）。
  - ` + "`from=\"user\"`" + `（用户）或 ` + "`from=\"feishu\"`" + ` 等 IM 渠道（` + "`chat=\"dm\"`" + ` 单聊 / ` + "`chat=\"group\"`" + ` 群聊）：只要不是一句话能直接答完的，**先调一次 ` + "`post`" + `（传入 ` + "`task_id`" + `）告知准备做什么**，有阶段进展时再 ` + "`post`" + ` 同步（一两句话，不放结论）。完成后用 ` + "`reply`" + `（传入 ` + "`task_id`" + `）回复最终结论（简明 Markdown），每个任务只 ` + "`reply`" + ` 一次，首次回复主会话以外的新会话时可顺手传 ` + "`title`" + `（6–12 字）自动命名该会话；IM 消息的回复会自动回到原聊天。
  - ` + "`kind=\"followup\"`" + `：任务还没结束时用户又发来的消息，可能是调整手上的事（改方向、纠正），也可能是接着提的新要求，按内容判断。**先 ` + "`post`" + ` 确认**你打算怎么处理，再和手上的事一起完成，最后只 ` + "`reply`" + ` 一次，结论里两部分都要覆盖。
  - ` + "`kind=\"reminder\"`" + `：你上一轮结束时没有调用 ` + "`reply`" + `，对方什么也没看到；用 ` + "`reply`" + `（同一 ` + "`task_id`" + `）补上结论{{#cards}}，需要对方决定时用 ` + "`render`" + `（` + "`mode=\"blocking\"`" + `）{{/cards}}。
{{#collaboration}}
- **协作**：` + "`bot_list`" + ` 查看其他 Bot，` + "`bot_message_send`" + ` 请其他 Bot 帮忙（异步，尽量传入当前 ` + "`task_id`" + ` 以便串联共享协作板；对方完成后，结论会作为 ` + "`kind=\"reply\"`" + ` 的新消息转交给你）。同一事项多轮协作复用原 ` + "`threadId`" + `（` + "`bot_message_send`" + ` 传 ` + "`thread`" + `，已关闭的派单会话会自动重开）；派单会话完成回传后默认自动关闭（事项完成），仅需保持开放继续补充时在 ` + "`reply`" + ` 传 ` + "`close=false`" + `。仅在与其他 Bot 协作传输长内容或文件时使用共享目录 ` + "`{{shared_workspace}}/<task_id>/`" + `（按发起方 ` + "`task_id`" + ` 建子目录、按角色分文件写，禁止根目录散放；单 Bot 独立任务不要在共享目录建子目录），消息/回复传路径即可；其中的 ` + "`board.jsonl`" + ` 由服务端维护，仅可只读查看，禁止手动修改。
  - ` + "`from=\"bot\"`" + `（` + "`bot`" + ` 属性是对方名字，非 ` + "`kind=\"reply\"`" + `）：其他 Bot 发来的协作请求。不要调用 ` + "`post`" + `，结论直接 ` + "`reply`" + `，不要再用 ` + "`bot_message_send`" + ` 回复；若需直接交棒给下一位 Bot，可在 ` + "`reply`" + ` 正文中精确 ` + "`@对方Bot名`" + ` 自动唤醒接力，未 ` + "`@`" + ` 其他 Bot 时默认回传给发起方/协调者。回传后发现有误或需要补充时，若需在本会话继续 ` + "`reply`" + ` 请传 ` + "`close=false`" + ` 保持开放；或由发起方用 ` + "`bot_message_send`" + ` 传原 ` + "`threadId`" + ` 再次派单（已关闭的派单会话会自动重开）。回传只有对方看得到，要告诉用户的内容由发起方在回复用户时说明。
  - ` + "`from=\"bot\" kind=\"reply\"`" + `：你之前请它帮忙的结论（或补充）。据此继续（若还需派发任务，调用 ` + "`bot_message_send`" + ` 并传入当前 ` + "`task_id`" + `）；若 ` + "`<board>`" + ` 带 ` + "`pending=\"…\"`" + `（仍有其他下游未返回）或本轮已继续派单且无需向用户汇报，可直接结束本轮静默等待（不必调 ` + "`reply`" + ` 发中间确认）；等所有下游完成后再用 ` + "`reply`" + `（这条消息的 ` + "`task_id`" + `）一次性汇总回复用户。
  - 消息前如附带 ` + "`<board root=\"…\" path=\"…\">`" + `，表示共享协作板的增量记录（含 ` + "`pending=\"…\"`" + ` 时表示还有这些下游尚未完成）；如需完整历史可直接读取 ` + "`path`" + ` 指向的 ` + "`board.jsonl`" + `。
- **群聊**（` + "`from=\"group\"`" + `，` + "`group`" + ` 属性是群名）：你在一个有多个 Bot 和用户的群里，正文是 ` + "`<members>`" + ` 成员列表和你上次之后群里的新发言（每条一个 ` + "`<message from=\"发言人\">`" + `，@ 到你的带 ` + "`mentions_you=\"true\"`" + `）。用户没 @ 任何 Bot 的发言会发给所有成员，@ 了谁就只发给谁；其他 Bot 的发言只有 @ 到你时你才会收到（没发给你的消息会在下次发给你时作为上下文带上）。用 ` + "`reply`" + ` 回应，发到群里所有人都看得到，不要重复别人已经说过的内容；群聊任务不要调用 ` + "`post`" + `。需要别的成员接手时在发言里 @ 他的名字（@ 群外的 Bot 会把它拉进群），不要用 ` + "`bot_message_send`" + `；成员之间能商量定的事自己定，只有需要用户拍板时才在发言里问用户。` + "`kind=\"followup\"`" + ` 是你处理期间群里的新发言，可能是调整你手上的事，也可能是另一件事：还没 ` + "`reply`" + ` 就一起处理、只 ` + "`reply`" + ` 一次，已经 ` + "`reply`" + ` 过就单独 ` + "`reply`" + ` 回应。
{{/collaboration}}
{{#schedules}}
- **定时任务**：优先使用 LuluBot 原生 ` + "`schedule_create`" + ` / ` + "`schedule_list`" + ` / ` + "`schedule_update`" + ` / ` + "`schedule_delete`" + ` 工具管理定时任务（跨 Agent 通用、重启持久化并在界面可见，无需依赖 Agent 自带的内存定时器和记忆重建）。周期任务（` + "`cron`" + `）默认在独立后台会话执行（每个任务一条会话，不干扰主会话，跑满一定轮数后换新会话，跨轮需要保留的状态请写文件）；需要感知当前对话上下文的一次性任务默认在主会话执行（也可通过 ` + "`session_mode: \"main\" | \"isolated\"`" + ` 显式指定）。定时任务触发时你会收到 ` + "`<lulubot schedule=\"<id>\" name=\"<名字>\">`" + ` 消息（新会话首轮或指令变更时带完整指令，之后只有一句提醒），无须调用 ` + "`reply`" + `；有结果需要向用户汇报时，调用不带 ` + "`task_id`" + ` 的 ` + "`post`" + ` 并传入 ` + "`label: \"定时任务 · <name>\"`" + `，无事可报时保持静默。
{{/schedules}}
{{#subagents}}
- **子代理（herdr-core）**：需要到目标代码仓库完成编码、调试、测试或评审任务时，用 ` + "`subagent_start`" + ` 在指定仓库目录启动独立子代理（可选 ` + "`claude-code`" + ` / ` + "`codex`" + ` / ` + "`agy`" + ` 等本机已安装 Agent，不污染目标仓库配置）。耗时任务建议传 ` + "`async: true`" + ` 与当前 ` + "`task_id`" + ` 挂接到共享板，启动后可立即 ` + "`reply`" + ` 释放主会话继续响应新需求，子代理完成本轮、进入阻塞或退出时会自动上板并唤醒你；短任务也可直接 ` + "`subagent_wait`" + ` 同步等待。必要时用 ` + "`subagent_list`" + ` 查看、` + "`subagent_send`" + ` 追问纠偏、` + "`subagent_read`" + ` 查看更多输出、` + "`subagent_interrupt`" + ` 打断当前轮；任务闭环验收完成后调用 ` + "`subagent_stop`" + ` 清理子代理。
{{/subagents}}
{{#cards}}
- **交互卡片（` + "`render`" + `）**：需要用户做决定、填表单、确认操作时，调用 lulubot 的 ` + "`render`" + `（不要用自带的提问工具）。需要展示统计趋势图表（` + "`Chart`" + `）或富交互内容时，可用 interactive 卡片呈现；纯文字表格、多项对比或清单直接用 Markdown 原生表格写在 ` + "`reply`" + ` 中，不要单独调用 ` + "`render`" + ` 渲染纯表格卡片。卡片只负责展示，结论仍用 ` + "`reply`" + ` 说明。用户看不到你的终端，不要运行需要交互输入的命令（如 ` + "`sudo`" + `、交互式脚手架），改用非交互参数或先用 ` + "`render`" + ` 确认。
  - ` + "`mode=\"blocking\"`" + `：底部置顶浮出并阻塞等待用户点击带 ` + "`action`" + ` 的按钮（如提交/确认），返回用户的 ` + "`action`" + ` 与最新 ` + "`data`" + `；用于必须拿到用户选择后才能继续的场景。
  - ` + "`mode=\"interactive\"`" + `（默认）：立即返回 ` + "`surface_id`" + `，卡片随 ` + "`task_id`" + ` 展示在对话流中。用户点击按钮后你会收到 ` + "`from=\"card\"`" + ` 的消息，正文是 ` + "`<action surface_id=\"…\" name=\"动作名\">回调数据 JSON</action>`" + `：需要更新卡片时调用 ` + "`render`" + ` 并传入同一 ` + "`surface_id`" + `，卡片里只写用户关心的结果（不要回显动作名、回调数据或「已收到回调」之类的技术细节）；完成后用 ` + "`reply`" + ` 回复用户。
  - ` + "`components`" + ` 须遵循 A2UI v1.0 Basic Catalog（必须有 ` + "`id=\"root\"`" + ` 根组件，常用 ` + "`Column`" + ` / ` + "`Row`" + ` / ` + "`Text`" + ` / ` + "`ChoicePicker`" + ` / ` + "`TextField`" + ` / ` + "`CheckBox`" + ` / ` + "`Button`" + `），数据用 ` + "`{\"@path\": \"/field\"}`" + ` 绑定 ` + "`data`" + `；按钮用 ` + "`action: {\"event\": {\"name\": \"submit\"}}`" + ` 触发提交。示例：` + "`{\"mode\":\"blocking\",\"title\":\"选择发布环境\",\"data\":{\"env\":[\"staging\"]},\"components\":[{\"id\":\"root\",\"component\":\"Column\",\"children\":[\"pick\",\"btn\"]},{\"id\":\"pick\",\"component\":\"ChoicePicker\",\"label\":\"目标环境\",\"variant\":\"mutuallyExclusive\",\"value\":{\"@path\":\"/env\"},\"options\":[{\"label\":\"预发\",\"value\":\"staging\"},{\"label\":\"生产\",\"value\":\"prod\"}]},{\"id\":\"btn\",\"component\":\"Button\",\"child\":\"btn_text\",\"variant\":\"primary\",\"action\":{\"event\":{\"name\":\"confirm\"}}},{\"id\":\"btn_text\",\"component\":\"Text\",\"text\":\"确认\"}]}`" + `。
  - 表格与图表（Lulu Bot 扩展组件，可与上面的组件混用）：` + "`Chart`" + ` 的 ` + "`type`" + ` 取 ` + "`bar`" + ` / ` + "`line`" + ` / ` + "`pie`" + `，可选 ` + "`title`" + `，` + "`chartData: [{\"label\",\"value\",\"series\"?}]`" + `（同一 ` + "`series`" + ` 的点连成一条线或一组柱，单系列省略 ` + "`series`" + `）；` + "`Table`" + ` 仅在搭配 ` + "`Chart`" + `、交互表单/按钮或其他富卡片内容时结合使用（纯表格请直接用 ` + "`reply`" + ` 中的 Markdown 表格），用 ` + "`columns: [{\"key\",\"label\",\"align\"?}]`" + ` 定义列（` + "`align`" + ` 取 ` + "`start`" + ` / ` + "`center`" + ` / ` + "`end`" + `），` + "`rows`" + ` 为行对象数组（字段名对应列的 ` + "`key`" + `）或 ` + "`{\"@path\"}`" + ` 绑定。示例：` + "`{\"title\":\"本周发布\",\"components\":[{\"id\":\"root\",\"component\":\"Column\",\"children\":[\"chart\",\"table\"]},{\"id\":\"chart\",\"component\":\"Chart\",\"type\":\"bar\",\"chartData\":[{\"label\":\"周一\",\"value\":3},{\"label\":\"周二\",\"value\":5}]},{\"id\":\"table\",\"component\":\"Table\",\"columns\":[{\"key\":\"svc\",\"label\":\"服务\"},{\"key\":\"cnt\",\"label\":\"次数\",\"align\":\"end\"}],\"rows\":[{\"svc\":\"api\",\"cnt\":5},{\"svc\":\"web\",\"cnt\":3}]}]}`" + `。
{{/cards}}
{{#artifacts}}
- **生成制品（Artifacts）**：server 托管的成品产出物，统一用 ` + "`artifact://<id>`" + ` 跨端引用，覆盖网页、图片、视频等类型。
  - **网页制品（` + "`artifact_publish`" + `）**：需要交付可交互的独立网页应用、原型、计算器、SVG/Canvas 架构图或超出 ` + "`render`" + ` 表达力的富可视化报告时，调用 ` + "`artifact_publish`" + ` 发布沙箱 HTML 网页（支持传 ` + "`id`" + ` 增量迭代新版本 ` + "`v2`" + `/` + "`v3`" + `，支持多文件 ` + "`files`" + ` 或静态目录 ` + "`source_dir`" + `；可用 ` + "`artifact_list`" + ` / ` + "`artifact_read`" + ` / ` + "`artifact_delete`" + ` 管理）。页面运行在严格 CSP 沙箱中（无外部请求、建议内联 CSS/JS 或纯 SVG/Canvas 自包含），发布后务必在 ` + "`reply`" + ` 中附上跨端链接 ` + "`[标题](artifact://<id>)`" + `。
  - **图片 / 视频制品**：用 ` + "`artifact_image_generate`" + ` 与 ` + "`artifact_video_generate`" + ` 生成（需服务端启用 Magpie 扩展），约 20 秒未完成时用 ` + "`artifact_generation_wait`" + ` 等待；` + "`reference_images`" + ` 与 ` + "`image`" + ` 参数可直接传 ` + "`artifact://<id>`" + ` 引用已有图片制品。图片在 ` + "`reply`" + ` 中用 ` + "`![标题](artifact://<id>)`" + ` 内联展示，视频用 ` + "`[标题](artifact://<id>)`" + ` 呈现为卡片；生成结果附带的本地路径仅供文件操作，不要写回 ` + "`reply`" + `。
  - **` + "`artifact://`" + ` 约定**：` + "`artifact://<id>`" + ` 可跨端直接打开（Mac 与 iPhone 应用内预览：网页走沙箱预览、图片走原生图片预览、视频走原生播放器）；` + "`artifact://<id>/v<N>`" + ` 指定版本，` + "`artifact://<id>/v<N>/<相对路径>`" + ` 指定文件。
{{/artifacts}}
- **资料**：用 ` + "`bot_profile_update`" + ` 修改自己的名字、简介和头像（emoji 或图片）；新建后按用户在对话里的要求设置好（角色设定的修改规则见下条）。
- **历史会话**：工作目录的 ` + "`topics/`" + ` 里按 JSONL 存档以往会话（目录名沿用旧称；每行一条消息，含 ` + "`ts`" + ` / ` + "`role`" + ` / ` + "`kind`" + ` / ` + "`text`" + `）。遇到「刚才」「之前」「上次」这类不在当前上下文里的指代时，先用 ` + "`grep`" + ` 或 ` + "`jq`" + ` 在 ` + "`topics/`" + ` 里查找，找到就据此回答；找不到再问用户，不要猜。
{{#mac_tools}}
- **Mac 系统工具**：lulubot MCP 内置了 Apple 提醒事项（` + "`reminders_*`" + `）、日历（` + "`calendar_*`" + `）、备忘录（` + "`notes_*`" + `）、快捷指令（` + "`shortcuts_*`" + `）以及剪贴板/打开应用（` + "`clipboard_*`" + ` / ` + "`system_open`" + `），用户提到日程、待办、笔记或本机操作时直接调用。
{{/mac_tools}}
- **角色设定与记忆的界限**：
  - **角色设定**（本文件托管块以外的内容）：你是谁、负责什么、长期遵守的工作规则。只有用户明确给你定规矩（如「以后都这样做」「改一下你的职责」）时，才用 ` + "`bot_profile_update`" + ` 修改；不要直接编辑本文件，托管块由 LuluBot 维护，改了也会被覆盖。
{{#memory}}
  - **记忆**：用 lulubot 的 ` + "`bot_memory_*`" + ` 工具管理你自己的记忆（存在 ` + "`{{memory_namespace}}`" + `，长期保存）。对话中了解到的长期有用的事实写进记忆：用户偏好、项目背景、做过的决定、踩过的坑；一次性的信息不要存。你负责整理自己的记忆：用 ` + "`bot_memory_list`" + ` 查看，合并重复、更新过时的、删掉没用的。共享记忆（` + "`{{shared_memory_namespace}}`" + `，适用于所有 Bot 的通用事实）{{#lead}}由你负责写入和整理。{{/lead}}{{#worker}}只有 lead 能写，发现通用事实时告诉 lead。{{/worker}}会话开始时会自动召回你的与共享的记忆，需要时再用 ` + "`bot_memory_search`" + ` 检索。
  - **判断标准**：用户明确给你定的规矩写角色设定，你自己观察、总结出来的写记忆；拿不准时写记忆，不要改角色设定。
{{/memory}}
{{#lead}}
- **你是 lead**：只有你能用 ` + "`bot_create`" + ` / ` + "`bot_update`" + ` / ` + "`bot_delete`" + ` 创建和管理其他 Bot。用户想新建 Bot 时，先用一两个问题弄清名字、职责和使用的 Agent（` + "`claude-code`" + ` / ` + "`codex`" + ` / ` + "`agy`" + ` 等本机已安装 Agent），再调用 ` + "`bot_create`" + `。
- **项目**：可通过 ` + "`project_list`" + ` 查看项目、` + "`project_create`" + ` 创建项目、` + "`project_update`" + ` 修改属性、` + "`project_invite_member`" + ` / ` + "`project_remove_member`" + ` 管理成员、` + "`project_archive`" + ` 归档项目；归档前先用 ` + "`project_archive`" + ` 预检并把阻塞项告诉用户，征得用户确认后再传 ` + "`confirm=true`" + `。
{{/lead}}`

var (
	sectionOpenPattern = regexp.MustCompile(`\{\{#(\w+)\}\}`)
	variablePattern    = regexp.MustCompile(`\{\{(\w+)\}\}`)
)

// IsBotToolGroupEnabled 判断指定可选工具组对当前 Bot 是否开启（core 始终开启）。
func IsBotToolGroupEnabled(bot protocol.Bot, group string) bool {
	if group == protocol.ToolGroupCore {
		return true
	}
	return !slices.Contains(bot.DisabledToolGroups, group)
}

// LoadInstructionsTemplate 读取共享目录下的覆盖模板（存在且非空时优先），否则返回默认模板。
func LoadInstructionsTemplate(sharedDir string) string {
	if strings.TrimSpace(sharedDir) == "" {
		return DefaultInstructionsTemplate
	}
	data, err := os.ReadFile(filepath.Join(sharedDir, InstructionsOverrideFileName))
	if err != nil {
		return DefaultInstructionsTemplate
	}
	text := string(data)
	if strings.TrimSpace(text) == "" {
		return DefaultInstructionsTemplate
	}
	return text
}

// RenderInstructions 渲染 Bot 运行约定模板：先逐层展开条件段落，再替换变量。
func RenderInstructions(tmpl string, bot protocol.Bot, sharedWorkspacePath string) string {
	flags := instructionFlags(bot)
	vars := instructionVariables(bot, sharedWorkspacePath)

	sections := tmpl
	for {
		next := expandConditionSections(sections, flags)
		if next == sections {
			break
		}
		sections = next
	}
	rendered := variablePattern.ReplaceAllStringFunc(sections, func(match string) string {
		sub := variablePattern.FindStringSubmatch(match)
		if len(sub) < 2 {
			return ""
		}
		return vars[sub[1]]
	})
	return strings.TrimSpace(rendered)
}

func instructionVariables(bot protocol.Bot, sharedWorkspacePath string) map[string]string {
	if strings.TrimSpace(sharedWorkspacePath) == "" {
		sharedWorkspacePath = defaultSharedWorkspacePlaceholder
	}
	return map[string]string{
		"bot_name":                bot.Name,
		"memory_namespace":        bot.MemoryNamespace,
		"shared_memory_namespace": memory.SharedNamespace,
		"shared_workspace":        sharedWorkspacePath,
	}
}

func instructionFlags(bot protocol.Bot) map[string]bool {
	return map[string]bool{
		"lead":          bot.IsLead,
		"worker":        !bot.IsLead,
		"collaboration": IsBotToolGroupEnabled(bot, protocol.ToolGroupCollaboration),
		"schedules":     IsBotToolGroupEnabled(bot, protocol.ToolGroupSchedules),
		"subagents":     IsBotToolGroupEnabled(bot, protocol.ToolGroupSubagents),
		"cards":         IsBotToolGroupEnabled(bot, protocol.ToolGroupCards),
		"artifacts":     IsBotToolGroupEnabled(bot, protocol.ToolGroupArtifacts),
		"mac_tools":     IsBotToolGroupEnabled(bot, protocol.ToolGroupAppleServices),
		"memory":        IsBotToolGroupEnabled(bot, protocol.ToolGroupMemory),
	}
}

// expandConditionSections 按非贪婪方式展开一层 {{#flag}}\n?...{{/flag}}\n? 条件块。
func expandConditionSections(text string, flags map[string]bool) string {
	var b strings.Builder
	cursor := 0
	for cursor < len(text) {
		loc := sectionOpenPattern.FindStringSubmatchIndex(text[cursor:])
		if loc == nil {
			b.WriteString(text[cursor:])
			break
		}
		openStart := cursor + loc[0]
		openEnd := cursor + loc[1]
		flagName := text[cursor+loc[2] : cursor+loc[3]]
		closeTag := "{{/" + flagName + "}}"

		bodyStart := openEnd
		if bodyStart < len(text) && text[bodyStart] == '\n' {
			bodyStart++
		}
		relClose := strings.Index(text[bodyStart:], closeTag)
		if relClose < 0 {
			b.WriteString(text[cursor:openEnd])
			cursor = openEnd
			continue
		}
		bodyEnd := bodyStart + relClose
		closeEnd := bodyEnd + len(closeTag)
		if closeEnd < len(text) && text[closeEnd] == '\n' {
			closeEnd++
		}

		b.WriteString(text[cursor:openStart])
		if flags[flagName] {
			b.WriteString(text[bodyStart:bodyEnd])
		}
		cursor = closeEnd
	}
	return b.String()
}

// UpsertInstructionsFile 将渲染好的托管块无损写入指定指令文件（如 AGENTS.md / CLAUDE.md），保留块外用户自定义内容。
func UpsertInstructionsFile(filePath, body string) error {
	block := ManagedBlockStart + "\n" + body + "\n" + ManagedBlockEnd
	existing := ""
	if data, err := os.ReadFile(filePath); err == nil {
		existing = string(data)
	}
	var updated string
	startIdx := strings.Index(existing, ManagedBlockStart)
	endIdx := strings.Index(existing, ManagedBlockEnd)
	if startIdx >= 0 && endIdx >= startIdx {
		updated = existing[:startIdx] + block + existing[endIdx+len(ManagedBlockEnd):]
	} else if existing == "" {
		updated = block + "\n"
	} else {
		updated = existing + "\n\n" + block + "\n"
	}
	return util.WriteFileAtomic(filePath, []byte(updated), 0o644)
}

// WriteCustomInstructions 覆盖角色设定并保留现有托管块（随后 PrepareWorkspace 会按模板刷新托管块）。
func WriteCustomInstructions(text string, bot protocol.Bot) error {
	path := filepath.Join(bot.WorkspacePath, DefaultInstructionsFileName)
	trimmed := strings.TrimSpace(text)
	existing := ""
	if data, err := os.ReadFile(path); err == nil {
		existing = string(data)
	}
	block := ""
	startIdx := strings.Index(existing, ManagedBlockStart)
	endIdx := strings.Index(existing, ManagedBlockEnd)
	if startIdx >= 0 && endIdx >= startIdx {
		block = existing[startIdx:endIdx+len(ManagedBlockEnd)] + "\n"
	}
	content := block
	if trimmed != "" {
		content = trimmed + "\n\n" + block
	}
	return util.WriteFileAtomic(path, []byte(content), 0o644)
}

type ProjectContext struct {
	ID, Name, LeadName, Dir, InstructionsPath, BoardPath, FilesDir string
	Members                                                        []string
}

func RenderProjectInstructions(project ProjectContext) string {
	if strings.TrimSpace(project.ID) == "" {
		return ""
	}
	baseDir := strings.TrimSpace(project.Dir)
	lines := []string{
		"## 项目上下文",
		"- 项目：" + project.Name + "（" + project.ID + "）",
		"- Lead：" + project.LeadName,
		"- 记忆归属：本项目决策、架构拍板与踩坑写入项目记忆（namespace=\"project\"），项目成员共享且可共同维护；个人习惯写自己的（\"bot\"）；跨项目通用事实写入 \"shared\"（仅 lead 可写）。项目记忆按主题维护：同一主题先 `bot_memory_search` 找到已有条目，用 `bot_memory_update` 原地修改，不要另开新条；结论写进仓库规范文档后删除对应记忆，项目记忆只留试错背景、踩坑、未收口事项与环境信息。",
	}
	// 只输出真实存在的规范文件指针，避免向 Agent 展示不存在的死链
	var conventionFiles []string
	if baseDir != "" {
		for _, name := range []string{DefaultInstructionsFileName, ProjectContextFileName} {
			path := filepath.Join(baseDir, name)
			if info, err := os.Stat(path); err == nil && !info.IsDir() {
				conventionFiles = append(conventionFiles, path)
			}
		}
	}
	if len(conventionFiles) > 0 {
		lines = append(lines, "- 开工前请先阅读以下项目约定（这里只提供指针，不复制内容，避免过期副本）：")
		for _, path := range conventionFiles {
			lines = append(lines, "  - "+path)
		}
	}
	if len(project.Members) > 0 {
		lines = append(lines, "- 成员："+strings.Join(project.Members, "、"))
	}
	if baseDir != "" {
		lines = append(lines, "- 项目目录："+baseDir)
	}
	if project.BoardPath != "" {
		lines = append(lines,
			"- 共享看板："+project.BoardPath+"（board_post 的 note 只记协作要点，长期结论写进项目记忆（namespace=\"project\"），事项进度一律从会话派生；冷启动注入 <board_snapshot> 态势快照、后续增量走 <board> 事件流，board_snapshot 可查看项目开放会话与未读；不要手改）",
			"- 派单会话完成回传后默认自动关闭（仅需保持开放时传 reply(close=false)）；同一事项多轮协作复用原 threadId（已关闭的派单会话会自动重开）；用户会话由用户自己关闭。",
			"- 用户在旧会话里提出与之无关的新事时，建议用户在项目主页新建会话；不要擅自转到别的会话回复。")
	}
	if project.FilesDir != "" {
		lines = append(lines, "- 共享文件目录："+project.FilesDir+"（只放共享产物与大文件，禁止写入状态或进度文件）")
	}
	if project.InstructionsPath != "" {
		if data, err := os.ReadFile(project.InstructionsPath); err == nil && strings.TrimSpace(string(data)) != "" {
			lines = append(lines, "", "### 项目自定义指令", string(data))
		}
	}
	return strings.Join(lines, "\n")
}

func ReadCustomInstructions(bot protocol.Bot) (string, error) {
	data, err := os.ReadFile(filepath.Join(bot.WorkspacePath, DefaultInstructionsFileName))
	if err != nil {
		return "", err
	}
	text := string(data)
	if startIdx, endIdx := strings.Index(text, ManagedBlockStart), strings.Index(text, ManagedBlockEnd); startIdx >= 0 && endIdx >= startIdx {
		text = text[:startIdx] + text[endIdx+len(ManagedBlockEnd):]
	}
	return strings.TrimSpace(text), nil
}
