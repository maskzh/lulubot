<p align="center">
  <img src="AppBundle/AppIcon.png" width="128" height="128" alt="LuluBot" />
</p>

<h1 align="center">LuluBot</h1>

<p align="center">
  <strong>Lulu Bot</strong> — 本地优先的跨端多 Bot 协作与编码 Agent 调度平台
</p>

<p align="center">
  <img alt="License" src="https://img.shields.io/badge/license-MIT-blue.svg" />
  <img alt="Platform" src="https://img.shields.io/badge/platform-macOS%2026%2B%20%7C%20iOS%2026%2B%20%7C%20Linux-111111.svg" />
  <img alt="Swift" src="https://img.shields.io/badge/Swift-6.2-F05138.svg?logo=swift&logoColor=white" />
  <img alt="Go" src="https://img.shields.io/badge/Go-1.27-00ADD8.svg?logo=go&logoColor=white" />
</p>

---

**Lulu Bot** 是一个跨 macOS / iOS / Linux 的本地优先多 Bot 协作与编码 Agent 调度平台：常驻管理 Claude Code、Codex、Antigravity、Pi 等外部 Agent，提供原生桌面端与移动端对话体验、系统级上下文采集、编码子 Agent 编排、定时任务、长期记忆、制品（Artifacts，网页 / 图片 / 视频）统一存储与 HTTP 托管，以及内置 Tailscale 远程接入。

> 完整开源，[MIT License](./LICENSE)。

## 📸 截图

<p align="center">
  <img src="docs/screenshots/mac.png" width="600" style="vertical-align: middle" alt="macOS 桌面端" />
  &nbsp;&nbsp;
  <img src="docs/screenshots/ios.png" width="264" style="vertical-align: middle" alt="iOS 端" />
</p>
<p align="center">
  <sub>macOS 桌面端</sub>&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;<sub>iOS 端</sub>
</p>

## ✨ 为什么是 LuluBot

- **本地优先**：所有会话、记忆与密钥都在你自己的机器（`~/.lulubot`）上，不经过第三方服务。
- **开放内核**：背后不是黑盒模型，而是由 [herdr-core](https://github.com/herdr-dev/herdr-core) 持久化托管的任意强 Agent——真正能读文件、跑命令、调 MCP 工具。
- **多端一致**：同一套服务端与协议，Mac、iPhone、CLI 与 IM 共用同一份 Bot、任务与上下文。
- **随时可达**：内置 Tailscale 节点，出门在外也能安全连接家里的 server。

## 🧩 核心能力

| 能力 | 说明 |
| --- | --- |
| 🤖 **多 Bot 常驻会话** | 每个 Bot 拥有独立工作目录、上下文与 Agent 会话；崩溃恢复后状态自动同步 |
| 🧠 **外部 Agent 托管** | 统一接入 Claude Code、Codex、Antigravity、Pi，支持模型切换与思考等级（effort）配置 |
| 🛠️ **编码子 Agent 编排** | 通过 MCP 工具在任意代码仓库启动、等待、追问、打断与停止子 Agent，不污染目标仓库配置 |
| 💬 **多端原生体验** | macOS 原生桌面端（菜单栏常驻、全局快捷键）与 iOS 原生 App，共享聊天行模型与设计系统，支持多服务器连接 |
| 🎨 **制品** | Bot 生成的网页（沙箱托管）、图片、视频统一存入制品库，Mac / iOS 独立制品入口直接预览与搜索 |
| 🗓️ **定时任务与长期记忆** | 原生托管定时任务（cron / 延时 / 定点），内置 [ai-memory](https://github.com/alphaonedev/ai-memory-mcp)，支持私有与共享记忆 |
| 📡 **IM 与通知** | 飞书 / Lark 私聊与群聊驱动 Bot，Bark 推送；支持 DeepSeek / Magpie 语音转文字输入 |
| 🪟 **系统能力桥接** | 日历、提醒事项、备忘录、快捷指令、剪贴板等 Mac 系统能力由连接中的 Mac App 反向承接 |
| 🌐 **远程访问** | 进程内嵌 `tsnet` Tailscale 节点，手机填 `lulubot.<tailnet>.ts.net` 即经 HTTPS 连接，无需暴露公网端口 |

## 🏗️ 架构

```text
┌────────────────────── 客户端 ──────────────────────┐
│   macOS App      iOS App      lulubot CLI          │
│   （系统能力）   （随身入口）   （脚本 / 调试）        │
└──────────┬──────────────┬───────────────┬──────────┘
           │  Unix Socket · WebSocket /v1 · Protocol v11
           ▼
┌──────────────── lulubot server（Go 单二进制）────────────────┐
│  事件引擎 · 任务生命周期 · 群聊 · 定时任务 · 飞书 IM · 记忆   │
│  MCP 工具箱 · 制品 HTTP 托管（严格沙箱）· 内嵌 tsnet 节点  │
│                                                              │
│  herdr-core ──▶ Claude Code / Codex / Antigravity / Pi       │
│  ai-memory  ──▶ 按 Bot 命名空间的长期记忆                     │
└──────────────────────────────────────────────────────────────┘
```

## 📦 项目组成

| 目录 | 说明 |
| --- | --- |
| `Sources/LuluBotCore/` | 零 UI 依赖的纯 Swift 业务层：模型、持久化、调度、协作、子 Agent 编排、本地化等 |
| `Sources/LuluBotKit/` | 客户端与 Go server 共用的 Protocol v11 JSON-RPC 协议与 SwiftNIO 传输（Unix Socket / WebSocket） |
| `Sources/LuluBotClient/` | Mac / iOS 共用的多服务器客户端状态层：连接池、事件镜像、草稿、远程文件缓存 |
| `Sources/LuluBotDesign/` | Mac / iOS 共用的 SwiftUI 设计系统（DS 令牌、头像、Markdown、聊天行模型与渲染、A2UI 卡片等） |
| `Sources/LuluBot/` | macOS 26/27 原生桌面端（菜单栏常驻、多 Bot 窗口、系统能力桥接、设置） |
| `Apps/iOS/` | iOS 26+ 原生 App（Xcode 工程）：对话列表、聊天页、独立制品 Tab、语音输入、内置 Tailscale |
| `server/` | Go 1.27 单二进制 `lulubot` server：常驻事件引擎、MCP 工具、IM（飞书 / Lark）、定时任务、记忆、制品托管与内嵌 `tsnet` 节点 |
| `Tools/tailnet/` | iOS 内置 Tailscale 静态库源码（独立 Go module，构建产物不入库） |
| `Tests/` | Swift Testing 单元测试与跨语言联调测试 |
| `docs/` | 架构与协议文档：[protocol-v11.md](docs/protocol-v11.md)、[server-client.md](docs/server-client.md)、[tailnet.md](docs/tailnet.md)、[deploy-linux.md](docs/deploy-linux.md)、[PRD.md](docs/PRD.md) |
| `scripts/` | 构建、签名、iOS Tailnet 框架构建与 Linux 发布脚本 |

## 🚀 快速开始

### 环境要求

- macOS 26+（Mac 桌面端）/ iOS 26+（iOS 端）
- Xcode（含 iOS SDK，用于构建 Mac / iOS 目标）与 Swift 6
- Go 1.27+（构建 `server/` 与 `Tools/tailnet/`）
- 可选：Apple 开发者账号（真机安装 iOS）、Tailscale、语音转文字 API Key（DeepSeek 或 Magpie）、飞书 / Lark 应用凭据

### 安装 macOS 桌面端

适合 macOS 26+（Apple Silicon）的预编译 App，内置 Go server、herdr-core 与 ai-memory，首次打开会自动拉起本机服务，无需另外安装 Server：

```bash
brew install --cask maskzh/tap/lulubot
```

- 公开发布包为 ad-hoc 签名、未经 Apple 公证，Homebrew 安装时会自动移除隔离标记；若手动下载 `LuluBot.zip` 解压，首次打开需右键选择「打开」，或到「系统设置 → 隐私与安全性」中点「仍要打开」。
- 使用前请先装好至少一个编码 Agent（Claude Code、Codex 或 Antigravity），并在 App 里创建你的第一个 Bot。

### 安装预编译 Server

只部署 Server 或用于 Linux 时，macOS arm64、Linux amd64 / arm64 均有预编译二进制：

```bash
# Homebrew
brew install maskzh/tap/lulubot-server
```

```toml
# ~/.config/mise/config.toml（mise 的 github 后端）
[tools."github:maskzh/homebrew-tap"]
version = "latest"
version_prefix = "lulubot-server-v"
version_regex = "^lulubot-server-v[0-9]+\\.[0-9]+\\.[0-9]+$"
asset_pattern = 'lulubot-{{ version }}-{{ os(macos="darwin") }}-{{ arch(x64="amd64") }}.tar.gz'
```

### 从源码构建

```bash
# 1. 运行测试
swift test                        # Swift 客户端、核心与设计系统测试
cd server && go test ./...        # Go server 测试

# 2. 构建 macOS 桌面端（输出到 dist/LuluBot.app）
./scripts/create-signing-cert.sh  # 首次可生成固定自签证书（不弹系统钥匙串授权提示）
./scripts/build-app.sh release

# 3. 构建 iOS App
./scripts/build-ios-tailnet.sh    # 生成内置 Tailscale 静态库（需要 Go，产物不入库）
```

若本机已有 Apple Development 证书，可设置 `LULUBOT_TEAM_ID=<你的 Team ID>` 优先使用；否则回退到自签证书 `LuluBot Local Signing`。

iOS：用 Xcode 打开 `Apps/iOS/LuluBotiOS.xcodeproj`，在 Signing & Capabilities 里选择自己的 Team，并把 App / Share / Widgets 三个 target 的 Bundle Identifier 改成自己的唯一前缀后，选择真机或模拟器运行。

### 单独运行 Go Server

```bash
cd server
go build -o lulubot ./cmd/lulubot
./lulubot server
```

Linux 部署、交叉编译与 systemd 配置见 [docs/deploy-linux.md](docs/deploy-linux.md)。

## 🖥️ 命令行

`lulubot` 单二进制同时提供 CLI：

| 命令 | 说明 |
| --- | --- |
| `lulubot server` | 启动后台服务（支持 `--listen`、`--token`、`--mcp-port`、`--tailnet`） |
| `lulubot status` | 查看各 Bot 运行状态 |
| `lulubot tasks [Bot 名] [-n 条数]` | 查看最近任务与回复 |
| `lulubot send <Bot 名> <消息>` | 给指定 Bot 发送用户消息 |
| `lulubot settings [show\|set\|secret\|test-bark]` | 查看或修改服务端设置（远程访问、Bark 推送、语音转文字与扩展），管理密钥与测试 Bark 推送 |
| `lulubot bot <list\|show\|create\|update\|delete\|make-lead\|switch-agent\|reset-context\|answer\|permission\|export\|import>` | Bot 管理与归档导出 / 恢复 / 迁移 |
| `lulubot agent <list\|update\|remove>` | 外部 Agent 管理 |
| `lulubot task <retry\|cancel>` / `chat <history\|search\|stop\|read\|unread\|pin\|unpin>` | 任务重试取消、会话历史搜索与已读/置顶状态 |
| `lulubot surface <list\|submit\|dismiss>` / `subagent <list\|stop>` | 交互卡片操作与编码子代理管理 |
| `lulubot group <list\|create\|rename\|delete\|remove-member\|send>` | 群聊管理 |
| `lulubot schedule <list\|create\|update\|run\|enable\|disable\|delete>` | 定时任务管理 |
| `lulubot tailnet <status\|peers\|logout>` | 内嵌 Tailscale 节点状态、设备与登录管理 |
| `lulubot artifact <list\|delete>` | 制品列表与删除 |
| `lulubot reload` / `refresh` / `stop [--shutdown]` | 重载磁盘状态、刷新 Bot 状态、停止服务 |
| `lulubot transcribe <音频文件>` | 调用服务端语音转文字 |
| `lulubot mcp [serve]` / `mcp call <Bot> <工具名> [--args JSON]` | stdio MCP 代理入口或调用内置 MCP 工具 |
| `lulubot hook` / `lulubot statusline` | Agent 生命周期钩子上报与状态栏用量上报 |
| `lulubot --help` / `lulubot --skill` | 命令帮助；`--skill` 输出面向 Agent 的完整命令说明（含写操作整份对象提交约定） |

## 🧰 内置 MCP 工具

Bot 通过 MCP 工具箱获得能力，可按 Bot 配置启停各工具组：

| 分组 | 工具 |
| --- | --- |
| 对话与卡片 | `reply` `post` `render` `bot_profile_update` |
| Bot 协作 | `bot_list` `bot_message_send` |
| 长期记忆 | `bot_memory_list` `bot_memory_search` `bot_memory_save` `bot_memory_update` `bot_memory_delete`（另有 `ai-memory` 共享记忆） |
| 定时任务 | `schedule_create` `schedule_list` `schedule_update` `schedule_delete` |
| 编码子 Agent | `subagent_start` `subagent_models` `subagent_list` `subagent_wait` `subagent_read` `subagent_send` `subagent_interrupt` `subagent_stop` |
| Bot 管理（Lead） | `bot_create` `bot_update` `bot_delete` |
| 制品与搜索 | `artifact_publish` `artifact_image_generate` `artifact_video_generate` `artifact_generation_wait` `artifact_list` `artifact_read` `artifact_delete`；`web_search` `web_fetch` |
| Mac 系统能力 | `calendar_events_list` `calendar_events_create`、`reminders_list` `reminders_create` `reminders_complete`、`notes_search` `notes_create`、`clipboard_read` `clipboard_write`、`shortcuts_list` `shortcuts_run`、`system_open` |

## 📁 数据与安全

- 运行时数据目录默认 `~/.lulubot`（配置、会话、制品、记忆、日志等），可通过 `LULUBOT_HOME` 覆盖。
- 密钥（如 `DEEPSEEK_API_KEY`、`BARK_PUSH_URL`、`BARK_ENCRYPTION_KEY`）支持环境变量、macOS 钥匙串或本地 `config/secrets.json`（`0600` 权限），不会写入日志或下发到客户端。
- 本机 MCP HTTP 入口只绑定回环地址并校验 Bearer 令牌；远程 WebSocket 支持令牌鉴权，推荐配合 Tailscale ACL 使用，详见 [docs/tailnet.md](docs/tailnet.md)。
- 请勿将裸 WebSocket 端口直接暴露到公网。

## 🧑‍💻 开发

- 工程内部约定、设计系统红线与提交规范见 [AGENTS.md](./AGENTS.md)（Claude Code 入口见 [CLAUDE.md](./CLAUDE.md)）。
- 协议与架构细节见 [docs/protocol-v11.md](docs/protocol-v11.md) 与 [docs/server-client.md](docs/server-client.md)。
- CI：`.github/workflows/swift.yml` 与 `.github/workflows/linux.yml`。

## 🤝 参与贡献

欢迎提交 Issue 与 Pull Request！请先阅读：

- 贡献指南：[CONTRIBUTING.md](./CONTRIBUTING.md)
- 行为准则：[CODE_OF_CONDUCT.md](./CODE_OF_CONDUCT.md)
- 安全漏洞请按 [SECURITY.md](./SECURITY.md) 私下报告，不要在公开 Issue 中披露漏洞。

## 📄 License

本项目基于 [MIT License](./LICENSE) 开源。第三方组件声明见 [THIRD_PARTY_NOTICES.md](./THIRD_PARTY_NOTICES.md)。

## 🙏 致谢

- [herdr-core](https://github.com/herdr-dev/herdr-core)
- [ai-memory](https://github.com/alphaonedev/ai-memory-mcp)
- [LobeHub Icons](https://github.com/lobehub/lobe-icons)
- [Tailscale](https://github.com/tailscale/tailscale)
