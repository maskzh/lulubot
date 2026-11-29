# AgentBot

基于 [`herdr-core`](https://github.com/herdr-dev/herdr-core) 的 macOS 原生多 Bot 协作与编码 Agent 调度桌面端：常驻管理多个外部 Agent（Claude Code / Codex / Antigravity 及自定义 CLI），提供系统级上下文采集、多模态内联交互、编码子 Agent 编排与崩溃自愈能力。

## 核心能力

- **多 Bot 常驻会话与独立窗口**：
  - 主窗口左侧常驻头像栏（双击或 `⌥⌘O` 打开独立窗口，独立窗口支持置顶跨 Space 跟随），每个 Bot 拥有独立草稿、上下文、工作目录、全局快捷键与持久化会话。
  - **一键重置会话上下文**：结束旧终端并轮换外部会话 ID，保留聊天记录与 `ai-memory` 长期记忆。
- **基于 `herdr-core` 的编码子 Agent 编排**：
  - Bot 可通过内置 MCP（`subagent_start` / `list` / `wait` / `read` / `send` / `interrupt` / `stop`）在任意代码仓库启动 Claude Code / Codex / AGY 等编码子 Agent，**零污染目标仓库配置**。
  - 对话界面实时展示子 Agent 进度、前台子命令（`foreground`）、跨重启准确耗时、可折叠终端输出抽屉、一键终端附着与一键停止。
- **高可靠崩溃恢复**：
  - `herdr-core` 独立常驻守护进程与 `AgentBotApp` 完全解耦；应用崩溃、强杀或升级重编期间，所有 Bot 与编码子 Agent 均在后台继续运行，重启后自动同步全部状态、结果与滞留请求。
- **原生 macOS 体验**：
  - 统一 `DesignSystem` 与 macOS 27 Liquid Glass 视觉规范；输入框与已发送气泡 1:1 内联微胶囊，点击附件直达官方 Quick Look（`QLPreviewPanel`）。
  - 系统级选区采集、框选截图、拖拽与剪贴板附件、原生 `ask_user` 问卷与 `blocked` 授权卡片、应用级焦点感知系统通知。
  - 内置 Mac 系统工具桥接（Apple 提醒事项、日历、备忘录、快捷指令、剪贴板、打开应用/链接）与共享关键词长期记忆（`ai-memory`）。

## 快速构建与安装

```bash
# 运行全部单元测试
swift test

# 打包并签名 Release 版（首次可运行 ./scripts/create-signing-cert.sh 生成固定证书）
./scripts/build-app.sh release

# 安装到 /Applications 并启动
rm -rf /Applications/AgentBot.app /Applications/Lulu.app
cp -R dist/Lulu.app /Applications/Lulu.app
open -a /Applications/Lulu.app
```

## 工程规范与自迭代

仓库架构、UI/HIG 规范与验收流程详见 [AGENTS.md](./AGENTS.md)（Claude Code 入口见 [CLAUDE.md](./CLAUDE.md)）。
