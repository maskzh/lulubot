# BotDock (MVP)

基于 `herdr-core` 的 macOS 原生系统入口应用：从系统任意位置一键采集当前界面上下文，投递给任意 Agent 驱动的 Bot，后台执行后仅回显最终结果。

## 核心能力（MVP）

- **不抢焦点全局浮窗（`⌥ Space`）**：通过 `NSPanel (.nonactivatingPanel)` 随处唤起，不破坏当前 App 选区与窗口焦点。
- **分层系统上下文采集**：
  - **L1 即时采集**：前台 App、窗口标题、选中文本（`AXSelectedText`）、浏览器当前 URL（Safari / Chrome / Arc / Edge / Brave）、Finder 选中文件路径。
  - **L2 按需采集**：前景窗口裁剪版 AX 语义树（`ax_tree.md`）。
  - **L3 视觉兜底**：基于 `ScreenCaptureKit` 截取当前窗口 PNG（`screenshot.png`）。
- **Bot 与共享能力注入**：
  - 每个 Bot 对应独立工作目录与 `herdr-core` 持久化会话，支持选择底层 Agent（已完整适配 `claude-code`、`agy`，已预留 `codex`、`hermes` 骨架）。
  - 自动初始化 `~/.botdock/shared/`，向各 Bot 注入共享记忆 MCP（`ai-memory`，按 Bot 分配 `AI_MEMORY_NAMESPACE`）与共享 Skills（内置 `botdock-inbox` 协议）。
- **双模式运行时**：
  - 检测到本机 `herdr-core`（`hc` 或 `herdr.sock`）时自动走持久化会话模式。
  - 未安装 `herdr-core` 时自动回退到 `local-fallback` 单次执行模式，开箱可测。
- **轻量结果展示**：监听 `inbox/<task-id>/result.md`，完成后弹窗展示最终结论，支持「复制结果 / 粘贴回原窗口 / 打开终端 attach」。

## 快速运行

```bash
# 运行单元测试
swift test

# 启动菜单栏 App
swift run BotDockApp
```

### 安装 herdr-core（推荐，启用持久化多会话）

```bash
curl -fsSL https://releases.herdr.dev/core/install.sh | sh
```

### 权限说明

首次读取其他 App 的窗口文本/选区或截取窗口时，需在 macOS「系统设置 → 隐私与安全性」中授予：
1. **辅助功能（Accessibility）**：读取窗口标题、选中文本、AX 界面树与「粘贴回原窗口」。
2. **屏幕录制（Screen Recording）**：使用「窗口截图」上下文。
