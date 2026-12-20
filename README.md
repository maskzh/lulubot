# LuluBot

**Lulu Bot** 是一个跨 macOS / iOS / Linux 的本地优先多 Bot 协作与编码 Agent 调度平台：
常驻管理 Claude Code、Codex、Antigravity、Pi 等外部 Agent，提供原生桌面端与移动端对话体验、系统级上下文采集、编码子 Agent 编排、定时任务、长期记忆、生成内容（网页 / 图片 / 视频）统一存储与 HTTP 托管与 Tailscale 远程接入。

> 完整开源，MIT License（[LICENSE](./LICENSE)）。

## 项目组成

| 目录 | 说明 |
| --- | --- |
| `Sources/LuluBotCore/` | 零 UI 依赖的纯 Swift 业务层：模型、持久化、调度、协作、子 Agent 编排、本地化、Tailnet 主机名等 |
| `Sources/LuluBotKit/` | 客户端与 Go server 共用的 Protocol v11 JSON-RPC 协议与 SwiftNIO 传输（Unix Socket / WebSocket） |
| `Sources/LuluBotClient/` | Mac / iOS 共用的多服务器客户端状态层：连接池、事件镜像、草稿、远程文件缓存 |
| `Sources/LuluBotDesign/` | Mac / iOS 共用的 SwiftUI 设计系统（DS 令牌、头像、Markdown、聊天行模型与渲染、A2UI 卡片等） |
| `Sources/LuluBot/` | macOS 26/27 原生桌面端（菜单栏常驻、多 Bot 窗口、系统能力桥接、设置） |
| `Apps/iOS/` | iOS 26+ 原生 App（Xcode 工程）：对话列表、聊天页、生成内容页、语音输入、内置 Tailscale |
| `server/` | Go 1.27 单二进制 `lulubot` server：常驻事件引擎、MCP 工具、IM（飞书/Lark）、定时任务、记忆、生成内容 HTTP 托管与严格沙箱、内嵌 `tsnet` 节点 |
| `Tools/tailnet/` | iOS 内置 Tailscale 静态库源码（独立 Go module，构建产物不入库） |
| `Tests/` | Swift Testing 单元测试与跨语言联调测试 |
| `docs/` | 架构与协议文档：[protocol-v11.md](docs/protocol-v11.md)、[server-client.md](docs/server-client.md)、[tailnet.md](docs/tailnet.md)、[deploy-linux.md](docs/deploy-linux.md)、[PRD.md](docs/PRD.md) |
| `scripts/` | 构建、签名、iOS Tailnet 框架构建与 Linux 发布脚本 |

## 主要能力

- **多 Bot 常驻会话**：每个 Bot 拥有独立工作目录、草稿、上下文与外部 Agent 会话；崩溃恢复后状态自动同步。
- **编码子 Agent 编排**：通过 MCP 工具在任意代码仓库启动、等待、追问、打断与停止 Claude Code / Codex / AGY 子 Agent，不污染目标仓库配置。
- **多端体验**：macOS 原生桌面端、iOS 原生 App（共享聊天行模型与设计系统），支持多服务器连接与远程文件按需预览。
- **生成内容**：Bot 生成的网页（沙箱托管）、图片、视频及扩展类型统一保存在服务端生成内容库，Mac / iOS 内直接预览，可按 Bot 查看列表。
- **IM 与通知**：飞书/Lark 私聊与群聊驱动 Bot，Bark 推送，macOS 系统能力（日历、提醒事项、备忘录、快捷指令、剪贴板等）桥接。
- **模型与思考等级**：支持外部 Agent 模型切换、思考等级（effort）配置，并在对话列表与聊天页展示厂商图标、精简模型名与思考仪表盘。
- **长期记忆**：内置 `ai-memory`，支持按 Bot 命名空间与共享记忆。

## 环境要求

- macOS 26+（Mac 桌面端）/ iOS 26+（iOS 端）
- Xcode（含 iOS SDK，用于构建 Mac / iOS 目标）
- Swift 6（随 Xcode 提供）
- Go 1.27+（构建 `server/` 与 `Tools/tailnet/`）
- 可选：Apple 开发者账号（真机安装 iOS）、Tailscale、语音转文字 API Key（DeepSeek 或 Magpie）、飞书/Lark 应用凭据

## 快速开始

### 1. 运行测试

```bash
# Swift 客户端、核心与设计系统测试
swift test

# Go server 测试
cd server && go test ./...
```

### 2. 构建 macOS 桌面端

```bash
# 首次可生成固定自签证书（不弹系统钥匙串授权提示）
./scripts/create-signing-cert.sh

# 打包并签名 Release 版，输出到 dist/LuluBot.app
./scripts/build-app.sh release
```

若本机已有 Apple Development 证书，可设置 `LULUBOT_TEAM_ID=<你的 Team ID>` 优先使用；否则回退到自签证书 `LuluBot Local Signing`。

### 3. 构建 iOS App

```bash
# 先生成内置 Tailscale 静态库（需要 Go，产物在 Apps/iOS/Frameworks/，不入库）
./scripts/build-ios-tailnet.sh
```

用 Xcode 打开 `Apps/iOS/LuluBotiOS.xcodeproj`，在 Signing & Capabilities 里选择自己的 Team，并把 App / Share / Widgets 三个 target 的 Bundle Identifier 改成自己的唯一前缀后，选择真机或模拟器运行。

### 4. 单独运行 Go server

```bash
cd server
go build -o lulubot ./cmd/lulubot
./lulubot server
```

Linux 部署与交叉编译见 [docs/deploy-linux.md](docs/deploy-linux.md)。

也可直接安装预编译二进制（macOS arm64、Linux amd64 / arm64）：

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

### 5. 数据与配置

- 运行时数据目录默认 `~/.lulubot`（配置、会话、生成内容、记忆、日志等），可通过 `LULUBOT_HOME` 覆盖。
- 密钥（如 `DEEPSEEK_API_KEY`、`BARK_PUSH_URL`、`BARK_ENCRYPTION_KEY`）支持环境变量、macOS 钥匙串或本地 `config/secrets.json`（0600 权限），不会写入日志或下发到客户端。
- Tailscale 接入与内置节点说明见 [docs/tailnet.md](docs/tailnet.md)。

## 开发文档

工程内部约定、设计系统红线与提交规范见 [AGENTS.md](./AGENTS.md)（Claude Code 入口见 [CLAUDE.md](./CLAUDE.md)）。

## 参与贡献与安全

- 贡献指南：[CONTRIBUTING.md](./CONTRIBUTING.md)
- 行为准则：[CODE_OF_CONDUCT.md](./CODE_OF_CONDUCT.md)
- 安全问题请按 [SECURITY.md](./SECURITY.md) 私下报告，不要在公开 Issue 中披露漏洞。

## License

本项目基于 [MIT License](./LICENSE) 开源。第三方组件声明见 [THIRD_PARTY_NOTICES.md](./THIRD_PARTY_NOTICES.md)。

## 致谢

- [herdr-core](https://github.com/herdr-dev/herdr-core)
- [ai-memory](https://github.com/alphaonedev/ai-memory-mcp)
- [LobeHub Icons](https://github.com/lobehub/lobe-icons)
- [Tailscale](https://github.com/tailscale/tailscale)
