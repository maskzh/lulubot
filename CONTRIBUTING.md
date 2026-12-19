# Contributing to LuluBot

感谢你愿意为 LuluBot 做贡献！提交 Issue 或 Pull Request 前请先阅读以下约定：

## 开发环境

- macOS 26+、Xcode（含 iOS SDK）与 Swift 6
- Go 1.27+（`server/` 与 `Tools/tailnet/`）
- 常用命令：
  - Swift 测试：`swift test`
  - Go 测试：`cd server && go test -race ./...`
  - `go vet`：`cd server && go vet ./...`

## 提交前检查

1. 新增功能或修复 Bug 请附带对应单元测试（Swift Testing 或 Go `testing`）。
2. 涉及 UI 的改动请遵循 `Sources/LuluBotDesign/DesignTokens.swift` 的 DS 令牌与 `AGENTS.md` 中的设计与工程红线，不要在组件内手写平台缩放或硬编码尺寸。
3. 代码注释使用中文，新增常量需要有注释说明用途。
4. 不要在仓库中提交任何密钥、Token、个人路径、团队证书/Team ID 或内部环境配置。
5. 运行相关单测并通过后再提交 PR，PR 描述请说明改动原因、方案与验证方式。

## Pull Request 流程

- 基于 `main` 创建主题分支（如 `feat/xxx`、`fix/xxx`）。
- 保持单个 PR 聚焦一个主题，避免无关格式化改动。
- 维护者会在 CI 与本地测试通过后合并。

## 安全漏洞

请不要在公开 Issue 中披露未修复的安全问题，请按 [SECURITY.md](./SECURITY.md) 的方式私下报告。
