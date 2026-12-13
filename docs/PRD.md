# LuluBot 需求与架构设计文档

> 本文档沉淀 LuluBot 的产品构想、核心设计边界、MVP 现状与后续迭代路线，便于跨设备继续开发。

---

## 1. 背景与核心痛点

当前本地多 Coding Agent（`claude-code`、`codex`、`agy`、`Hermes`）能力很强，但日常使用存在两个明显断点：

1. **入口割裂**：每次想让 Agent 帮手，都需要切回终端/IDE、复制粘贴上下文、说明自己在看哪个页面或哪个文件，打断当前工作流。
2. **上下文采集成本高**：用户正在浏览的网页、选中的文本、Finder 选中的文件、甚至某个无法复制文本的窗口界面，缺乏系统级的「一键捕获并结构化投递」能力。

## 2. 产品定位

**LuluBot = 开放、可插拔 Agent 版的 macOS Siri（系统级 AI 入口与屏幕上下文感知层）**。

- **形态接近 Siri**：系统级常驻、随处可呼出（快捷键 / 语音 / 划词 / 右键 / 拖拽），天生具备「看懂你当前屏幕与正在使用的 App」的能力，说完指令立刻回到当前工作，只看最终结果或动作回填。
- **内核完全开放（区别于封闭 Siri）**：
  - 背后不是黑盒，而是由 `herdr-core` 持久化托管的任意强 Agent（`claude-code`、`codex`、`agy`、`Hermes`），真正能动手读文件、跑命令、调 MCP 工具。
  - 对外信息结构是 **Bots**：创建一个 Bot ≈ 创建一个持久化 Agent 会话 + 独立工作目录（如私人助理 Bot、研发 Bot、阅读 Bot）。
  - 内置共享能力层：共享记忆 MCP（如 `ai-memory`，按 Bot 分配 namespace 兼顾隔离与共享）、共享 MCP 池、共享 Skills 库（能力可随使用持续扩展）。
- **核心优先级：输入第一，输出极简**：
  - 第一优先级是把「从系统任意位置无感输入 + 精准获取屏幕上下文」做到极致（对标 Raycast / ChatGPT macOS / Gemini）。
  - 输出不做复杂的流式 IM 聊天窗口，后台持久化执行，完成后只回显**最终结果**（一键复制 / 粘贴回原窗口 / 打开终端 `attach` 接管）。

---

## 3. 输入入口矩阵与 4 级上下文采集管线（第一优先级）

### 3.1 全场景输入入口矩阵（对标 Raycast / ChatGPT / Gemini）

| 类别 | 输入入口 | 对标参考 | 状态 |
| --- | --- | --- | --- |
| **全局唤起** | 全局快捷键浮窗（不抢焦点 `NSPanel`，默认 `⌥Space`） | ChatGPT `⌥Space` / Raycast | MVP 已完成 |
| **菜单栏** | Menu Bar 快速唤起 / Bot 管理 / 最近结果 | macOS 原生工具 | MVP 已完成 |
| **划词直达** | 任意 App 选中文本后一键带着选区呼出 | Raycast Quick AI / PopClip | 规划中 (P1) |
| **系统右键** | macOS Services（`NSServices`）右键「发送到 LuluBot」 | macOS 原生 / Raycast | 规划中 (P1) |
| **拖拽与粘贴** | 浮窗/菜单栏拖拽文件·图片·链接 + `⌘V` 直接粘贴为附件 | ChatGPT / Gemini | 规划中 (P1) |
| **截图输入** | 交互式框选截图 + 整窗截图 + 全屏截图 | ChatGPT Take Screenshot | 整窗已完成 / 框选 P1 |
| **语音输入** | 按住说话（Push-to-Talk）实时转写或音频直传 | Siri / ChatGPT Voice / Gemini | 规划中 (P2) |
| **App 挂接** | Work with Apps（显式绑定终端 / IDE / 浏览器等运行中 App） | ChatGPT macOS | 规划中 (P2) |
| **系统分享与外部触发** | Share Extension、URL Scheme (`lulubot://`)、CLI、Shortcuts | Raycast Deeplink / Siri | 规划中 (P3) |

### 3.2 4 级上下文自动降级管线（视觉截图 + 本地 OCR 为终极兜底）

优先获取精准、无误差、包含屏幕外信息的**结构化上下文**，覆盖不到或界面偏视觉时自动降级到截图兜底：

```text
L1 App 专属提取器（最准：Finder 选中文件路径 / 浏览器 URL+正文 / 终端滚屏 / IDE 当前文件）
      ↓ 覆盖不到时
L2 选区捕获（AXSelectedText → 失败则无感 ⌘C 剪贴板快照回退，50ms 内还原原剪贴板）
      ↓ 无选区或需整页信息时
L3 通用 AX 语义树（采集前对目标 App 设置 AXManualAccessibility=true 唤醒 Electron/Chromium）
      ↓ 仍拿不到、或界面偏视觉（图表/Canvas/图片/加密 PDF）时
L4 终极兜底：截图（整窗 / 交互框选）+ Apple Vision 离线本地 OCR（同时产出原图与文本）
```

---

## 4. 系统分层架构

```text
┌─────────────────────────────────────────────────────────┐
│ 1. 系统入口与上下文采集层 (macOS Native / Swift)           │
│    全局浮窗(NSPanel 不抢焦点) · 菜单栏 · (后续: 右键/拖拽)  │
│    L1: 前台 App/窗口/选区/浏览器 URL/Finder 文件          │
│    L2: AXUIElement 裁剪版界面语义树                      │
│    L3: ScreenCaptureKit 窗口截图                         │
├─────────────────────────────────────────────────────────┤
│ 2. Bot 抽象与任务调度层 (LuluBotCore)                     │
│    Bot 元数据 · 附件归档 · 任务队列与结果监听   │
├─────────────────────────────────────────────────────────┤
│ 3. 共享能力层 (~/.lulubot/shared/)                        │
│    共享记忆 MCP (ai-memory) · 共享 MCP Pool · 共享 Skills │
│    通过 AgentAdapter 幂等注入各引擎配置/软链               │
├─────────────────────────────────────────────────────────┤
│ 4. 运行时层 (herdr-core + 本地兜底)                       │
│    内置 Herdr Core.app（hc CLI，独立 HC_SESSION=lulubot）  │
│    除 Agent 外全部内置；无 hc 时回退 local-fallback       │
└─────────────────────────────────────────────────────────┘
```

---

## 5. 关键设计决策

### 4.1 附件投递：文件归档 + 子标签内联
避免将大段文本/AX 树直接写入 PTY（易引发转义、换行提前提交、终端刷屏问题），也不让 Agent 先读一份清单再去读文件。消息带的截图与临时附件拷进 Bot 工作区的独立目录（没有要拷的文件时不建目录），附件信息（`MessageAttachments`）存在任务记录上：

```text
<bot-workspace>/inbox/<task-id>/
├── screenshot.png    # 可选：框选截图
└── attachments/      # 可选：剪贴板 / 拖放 / IM 渠道的临时文件
```

投递时附件以子标签内联在正文前：`<attachment kind="image|file|video|audio|url" name="…" path="绝对路径或链接"/>`、`<quote from="reply|user">引用原文</quote>`、`<selection app="…" window="…"/>`（划词原文已展开在正文里，这里只标来源），Agent 拿到路径直接读取。

投递给会话的消息统一用 XML 标签包裹：`<lulubot task="<id>" from="<来源>" kind="<类型>">正文</lulubot>`（`from` 取 `user` / `bot`（附 `bot` 名）/ `group`（附 `group` 群名，正文为 `<members>` 与逐条 `<message from>`）/ `card`（正文为 `<action>`）/ IM 渠道（附 `chat="dm|group"`）；`kind` 取 `followup` / `reminder` / `reply`，新任务不写；没有的属性不写），正文保留换行；定时任务为 `<lulubot schedule="<id>" name="名字">`。怎么回应各类消息只写在 Bot 的 AGENTS.md 托管块，消息本身只带数据（`BotMessageEnvelope`）。

### 4.2 轻量结果回显机制
- Agent 通过内置 `lulubot-mcp` 的 `reply` 工具回复用户（不依赖脆弱的 PTY ANSI 输出解析），一个任务只回复一次，收到回复任务即完成。
- 任务过程（读文件、运行命令等实时动作）由 App 自动记录，回复顶部折叠展示，不需要 Agent 汇报进度。
- 没有回复时由 herdr 的 turn（离开 working 即 turn + 1）兜底判定本轮结束；Agent 上报 error（如用量耗尽）立即失败并展示原话。
- 兜底：本轮结束却没有任何回复时，向 Agent 补发一次「提醒」，仍无回复才标记失败。

### 4.3 多 Agent 统一能力注入（`AgentAdapter`）
不同引擎的 MCP 配置、Skills 路径、指令文件格式不同，由 `AgentAdapter` 在创建 Bot 及每次投递前幂等生成/软链：

| 引擎 | MVP 状态 | MCP 配置注入 | Skills 软链目标 | 指令文件 |
| --- | --- | --- | --- | --- |
| `claude-code` | 已完成 | `<ws>/.mcp.json` | `<ws>/.claude/skills/` | `<ws>/AGENTS.md`（工作区设置 `instructionFiles` 固定为 `claude-md-or-agents-md`） |
| `agy` | 已完成 | 无工作区级 MCP，只认全局 `~/.gemini/config/mcp_config.json` 或插件 `~/.gemini/config/plugins/<name>/mcp_config.json`（LuluBotMCP 以插件形式注入） | `<ws>/.agents/skills/` | `<ws>/AGENTS.md` |
| `codex` | 骨架预留 | `<ws>/.lulubot/mcp.json` | 待按最终规范补齐 | `<ws>/AGENTS.md` |
| `hermes` | 骨架预留 | `<ws>/.lulubot/mcp.json` | 待按最终规范补齐 | `<ws>/AGENTS.md` |

### 4.4 对话式创建 Bot
创建 Bot 只选择 Agent（目前仅 agy）。LuluBot 生成草稿 Bot 并投递 `[lulubot-onboarding]` 消息，由 agent 主导对话确定名字、职责与偏好，确认后写入工作区 `AGENTS.md` 与 `.lulubot/profile.json`；LuluBot 读取 profile 完成创建。

### 4.5 不抢焦点的系统体验
- 浮窗采用 `NSPanel` + `.nonactivatingPanel` + `.floating` + `.canJoinAllSpaces`。
- `ContextCaptureService` 持续追踪「上一个非 LuluBot 前台应用」，避免点击菜单栏或呼出浮窗时丢失采集目标。

---

## 6. 当前 MVP 状态（已完成）

- [x] SwiftPM 纯原生 macOS App（macOS 26+，Swift 6 严格并发模式，零第三方依赖；UI 遵循系统标准控件与 Liquid Glass）
- [x] `LuluBotCore` 核心库与单元测试（5/5 passed）：`BotStore`、`ContextSelection`、`writeTask`、`ClaudeCodeAdapter`、`AgyAdapter`、`JSONRPCRequest`
- [x] `HerdrSocketClient`（POSIX Unix Domain Socket JSON-RPC 2.0）+ `HerdrCoreRuntime` + `LocalFallbackRuntime`
- [x] L1/L2/L3 系统界面上下文采集（`AccessibilityCapturer` + `ScreenCapturer` + `ContextCaptureService`）
- [x] 全局快捷键 `⌥ Space` 唤起浮窗、Context Chips 一键开关、Menu Bar 管理面板、新建 Bot 表单、结果回显卡片（复制 / 粘贴回原窗口 / 打开终端 attach）

---

## 7. 后续迭代路线（Roadmap）

### P1：把输入入口与 `herdr-core` 闭环打磨到日常可用
1. **打包标准 `.app` Bundle**：补 `Info.plist`（配置 `LSUIElement=1`、辅助功能/屏幕录制/AppleEvents 权限文案）与打包脚本，解决 `swift run` 模式下 macOS 权限归属到 Terminal 的问题。
2. **接入 `herdr-core` 实时事件流**：在安装 `herdr-core` 的设备上实测 `rpc.discover` / `events.subscribe` / `hc send`，补齐 `working → idle` 状态推送与 `hc read` 尾部输出兜底。
3. **更多系统入口**：
   - macOS Services（任意 App 选中文本/文件右键「发送到 LuluBot」）。
   - 拖拽文件/图片/URL 到浮窗或菜单栏图标。
   - 结果卡片支持「直接追问一句」（复用同一个 Bot 会话）。

### P2：深度系统界面上下文增强
1. **高频 App 专属采集器**：Ego Lite / 飞书 / Slack / VS Code / Cursor / Xcode / 终端（读取当前文档、选中代码行号、聊天上下文）。
2. **框选区域截图 & 本地 OCR**：支持只截屏幕局部区域（配合 `Vision` 框架做离线 OCR，对不支持图片的模型同样友好）。
3. **上下文智能推荐 Bot**：根据前台 App / URL 规则自动预选最匹配的 Bot。

### P3：共享能力管理 UI、全引擎补齐与远程运行时
1. **共享 MCP / Skills 可视化管理界面**：在 App 内增删共享 MCP、按 Bot 勾选开关。
2. **补齐 `codex` 与 `hermes` 完整 Adapter**。
3. ~~**内置轻量 `lulubot-mcp`**：提供回传工具替代纯文件写入约定~~（已完成：`reply`）。
4. **远程 `herdr-core` Server 支持（远期备忘，优先级低于输入入口）**：
   - 基于 `herdr-core` 原生的 `ssh <host> hc connect`（JSON-RPC 2.0 / framed stream over SSH/Tailscale），新增 `RemoteHerdrRuntime`。
   - Context Bundle 通过 `herdr-core` `file.*` RPC 或 SSH 同步到远端，使 Mac 端只做极轻的入口与上下文采集，多台设备共享同一套远程 Bots 与记忆。
