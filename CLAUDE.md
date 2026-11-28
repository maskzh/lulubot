# CLAUDE.md

本仓库的架构地图、设计系统红线（macOS 27 Liquid Glass / `DesignSystem.swift`）、`herdr-core` 运行时契约以及构建签名验收流程，统一维护在 [AGENTS.md](./AGENTS.md)。

修改任何代码前请先完整阅读 [AGENTS.md](./AGENTS.md) 并严格遵守其中约定；每次改动完成后必须跑通 `swift test`，并在需要验收桌面端时使用 `./scripts/build-app.sh release` 保持 `AgentBot Local Signing` 固定签名后安装验证。
