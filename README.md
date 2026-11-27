# AgentBot (v0.2)

基于 `herdr-core` 的 macOS 原生系统级 AI 入口（开放版 macOS Siri）：默认以 `agy` 为主力 Agent，从系统任意位置一键采集当前界面上下文，投递给目标 Bot，后台执行后只回显最终结果。

## 核心能力

- **全场景系统入口**：
  - **不抢焦点全局浮窗（`⌥ Space`）**：通过 `NSPanel (.nonactivatingPanel)` 随处唤起，不破坏当前 App 选区与窗口焦点。
  - **拖拽 & 粘贴附件**：直接拖入文件/图片/网页链接到浮窗，或按 `⇧⌘V` 从剪贴板导入截图/文件。
  - **交互式框选截图 + 整窗截图**：自动触发 OCR 识别（优先 DeepSeek `/v1/tools/ocr`，未配置时自动降级 Apple Vision 本地离线 OCR）。
  - **语音输入**：一键录音（16kHz 16-bit PCM WAV）并调用 DeepSeek `/v1/tools/asr` 转写填入输入框。
  - **macOS 右键 Services**：打包为 `.app` 后，在任意 App 选中文本或 Finder 文件右键即可「发送到 AgentBot」。
- **4 级系统上下文采集**：
  - 前台 App/窗口标题、浏览器 URL（Safari / Chrome / Arc / Edge / Brave）、Finder 选中文件。
  - `AXSelectedText` 选区捕获 + **无感 `⌘C` 剪贴板快照回退**（大幅提升 Electron / WebView 选区抓取成功率）。
  - 采集前自动发送 `AXManualAccessibility=true` 唤醒 Electron/Chromium 无障碍树，提取裁剪版 `ax_tree.md`。
  - 终极兜底：截图（整窗 / 框选）+ DeepSeek OCR / Apple Vision 本地 OCR。
- **轻量结果回显**：监听 `inbox/<task-id>/result.md`，弹窗只呈现最终结论，支持「复制结果 / 粘贴回原窗口 / 继续追问 / 打开终端 attach」。

## 快速运行与打包

```bash
# 运行单元测试
swift test

# 开发模式直接运行
swift run AgentBotApp

# 打包为标准 AgentBot.app（含 Info.plist、NSServices 与 ad-hoc 签名）
./scripts/build-app.sh release
cp -R dist/AgentBot.app /Applications/
```

## DeepSeek OCR / 语音（ASR）配置（可选）

设置环境变量或在 `~/.agentbot/deepseek.json` 中写入即可启用 DeepSeek `/v1/tools/ocr` 与 `/v1/tools/asr`（未配置时截图 OCR 自动回退 Apple Vision 离线识别）：

```json
{
  "apiKey": "sk-...",
  "baseURL": "https://api.deepseek.com"
}
```

## 权限说明

推荐使用 `./scripts/build-app.sh` 打包后的 `AgentBot.app` 运行，以便 macOS 稳定记住权限归属：
1. **辅助功能（Accessibility）**：读取窗口/选区/AX 树、无感选区回退与「粘贴回原窗口」。
2. **屏幕录制（Screen Recording）**：整窗截图与框选截图。
3. **麦克风（Microphone）**：语音输入指令。
