<p align="center">
  <img src="AppBundle/AppIcon.png" width="112" height="112" alt="Lulu Bot" />
</p>

<h1 align="center">Lulu Bot</h1>

<p align="center">
  本地优先的跨端多 Bot 协作平台
</p>

<p align="center">
  <img alt="License" src="https://img.shields.io/badge/license-MIT-blue.svg" />
  <img alt="Platform" src="https://img.shields.io/badge/platform-macOS%2026%2B%20%7C%20iOS%2026%2B%20%7C%20Linux-111111.svg" />
</p>

<p align="center">
  <img src="docs/screenshots/mac.png" width="600" style="vertical-align: middle" alt="macOS 桌面端" />
  &nbsp;&nbsp;
  <img src="docs/screenshots/ios.png" width="240" style="vertical-align: middle" alt="iOS 端" />
</p>

## 特性

- **本地优先**：会话、长期记忆（[ai-memory](https://github.com/alphaonedev/ai-memory-mcp)）与密钥全部留在你的机器（`~/.lulubot`），不经过第三方服务。
- **开放 Agent 内核**：通过 [herdr-core](https://github.com/herdr-dev/herdr-core) 常驻托管 Claude Code、Codex、Antigravity、Pi 等外部 Agent，并支持按需调度子 Agent。
- **多端统一体验**：macOS / iOS 原生客户端与 CLI 共用同一 Go 服务端，围绕**对话、项目、制品**提供多 Bot 协作、定时任务、网页/媒体制品托管与 Mac 系统能力桥接。
- **随处安全接入**：进程内嵌 [Tailscale](https://github.com/tailscale/tailscale)（`tsnet`）节点，无需暴露公网端口即可跨设备直连。

## 安装

使用前需在本机安装至少一个外部 Agent（如 Claude Code、Codex、Antigravity 或 Pi）。

```bash
# macOS 桌面端（Apple Silicon，内置 server / herdr-core / ai-memory）
brew install --cask maskzh/tap/lulubot

# 仅安装 Server（macOS / Linux）
brew install maskzh/tap/lulubot-server
```

> CLI 用法见 `lulubot --help`；Linux 部署见 [docs/deploy-linux.md](docs/deploy-linux.md)。

## 从源码构建

需要 macOS 26+、Xcode（Swift 6）与 Go 1.27+。

```bash
# 运行测试
swift test
(cd server && go test ./...)

# 构建 macOS 桌面端（输出到 dist/LuluBot.app）
./scripts/build-app.sh release

# 单独运行 Go Server
(cd server && go run ./cmd/lulubot server)
```

iOS 端：先执行 `./scripts/build-ios-tailnet.sh` 生成内置 Tailscale 静态库，再用 Xcode 打开 `Apps/iOS/LuluBotiOS.xcodeproj` 配置签名后运行。

## License

基于 [MIT License](./LICENSE) 开源（[第三方组件声明](./THIRD_PARTY_NOTICES.md)）。致谢 [herdr-core](https://github.com/herdr-dev/herdr-core)、[ai-memory](https://github.com/alphaonedev/ai-memory-mcp)、[LobeHub Icons](https://github.com/lobehub/lobe-icons) 与 [Tailscale](https://github.com/tailscale/tailscale)。
