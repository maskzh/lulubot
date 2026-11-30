# 鹿鹿（Lulu）项目研发交接文档

> 本文档面向接手 `/Users/zyc/Workspaces/maskzh/lulubot` 仓库并继续自迭代开发 **鹿鹿 / Lulu** 的 AI Agent（包括鹿鹿自身及其编码子 Agent）与开发者。
> **阅读顺序**：先读完本文档掌握当前快照与自举注意事项，再结合根目录 [AGENTS.md](../AGENTS.md) 严格遵守架构与 macOS 27 HIG 红线。

---

## 1. 项目快照（交接基线）

| 项目 | 当前状态 |
| --- | --- |
| **产品名称** | 中文：**鹿鹿** ／ 英文：**Lulu** |
| **产品定位** | macOS 26/27 原生多 Bot AI 桌面助手 & 编码子 Agent 编排工作台 |
| **仓库路径** | `/Users/zyc/Workspaces/maskzh/lulubot` |
| **Git 分支与基线** | `main`（已同步 `origin/main`：`6f7f409`） |
| **本地安装路径** | `/Applications/LuluBot.app`（访达中文系统显示「鹿鹿」，英文系统显示「Lulu」） |
| **Bundle ID / 可执行名** | `com.maskzh.LuluBot` / `LuluBotApp`（**严禁改动**，见第 4 节） |
| **固定签名证书** | `LuluBot Local Signing`，存于专用钥匙串 `~/Library/Keychains/lulubot-signing.keychain-db`（`scripts/create-signing-cert.sh` 命令行创建，不弹窗；p12 备份与口令在 `~/.config/lulubot/`），保持 macOS TCC 权限不失效 |
| **运行时守护进程** | 内置 `herdr-core`（`HC_SESSION=lulubot`），数据目录 `~/.lulubot` |
| **质量基线** | `swift test` **41/41 通过**，全 Target Swift 6 严格并发零告警 |

---

## 2. 已落地核心能力总览

1. **多 Bot 架构与常驻解耦运行时**
   - 所有主 Bot（`bot-*`）与编码子 Agent（`sub-*`）均托管在独立常驻进程 `herdr-core` 中；App 崩溃、重编、强杀重启均不中断终端会话，启动与重连自动全量恢复状态、子 Agent 列表、未读结果与系统动作桥接。
   - 提取 `herdr` 实时遥测（`turn` / `title` / `foreground` 子命令 / `status_ms` / `progress` / `exit_code`），驱动思考态真实状态展示、真实耗时与异常退出诊断。
2. **编码子 Agent 编排（Subagent Orchestration）**
   - `SubagentCoordinator` + `lulubot-mcp` 暴露 7 个 `subagent_*` 工具（`start` / `list` / `wait` / `read` / `send` / `interrupt` / `stop`），支持 Claude Code / Codex / AGY 跨仓库并行开发，且**零污染目标 Git 仓库**。
   - 对话流内置子 Agent 进度面板（状态点、前台命令、真实耗时、一键终端接管/停止）。
3. **原生 macOS 26/27 Liquid Glass 体验与视觉统一**
   - **品牌视觉**：鹿皮焦糖色（`BrandTheme.accent = #B06B30`）+ 鹿鹿头像应用图标（图形定义 `FawnFacePainter.swift`，`scripts/make-app-icon.sh` 绘制 `AppBundle/AppIcon.png` 并生成 `.icns`）+ 同一角色（圆脸、耳朵、鹿角，脸斑镂空、眼睛鼻头实心）剪影的 18pt Template 菜单栏图标（`MenuBarIcon.swift`）。
   - **菜单栏与窗口**：菜单栏原生下拉菜单展示每个 Bot 圆形头像；支持主窗口（左侧常驻 Bot 头像栏 + LRU 保活最近 6 个 Bot 滚动位置）与多 Bot 独立置顶窗口。
   - **交互细节**：`@` 内联微胶囊、Quick Look 文件预览、`PopoverEventMonitor` 统一浮动菜单键盘导航与点外收起、应用级原生系统通知（`AppNotificationService`）、**开启新话题 / New Topic**（`⌥⌘N`，轮换外部 Agent 会话 ID，保留聊天记录与长期记忆）。
4. **双语国际化（简体中文 + English）**
   - `Sources/LuluBotCore/Support/Localization.swift` 提供线程安全 `L(_ zh:, _ en:)` 与 `L10n`；设置 → 通用支持「跟随系统 / 简体中文 / English」即时切换，无需重启。
   - 包级 `AppBundle/Localization/{zh-Hans,en}.lproj/InfoPlist.strings` + `LuluBot.app` 包名，确保访达、聚焦搜索、服务菜单与系统权限面板原生双语展示。

---

## 3. 核心目录与高频文件索引

```text
lulubot/
├── AGENTS.md                            # 工程与 macOS 27 HIG 硬性红线（必读）
├── docs/
│   ├── PRD.md                           # 产品设计文档
│   └── HANDOFF.md                       # 本文档（交接基线与自迭代指南）
├── AppBundle/
│   ├── Info.plist                       # Bundle 元数据、URL Schemes (lulu://, lulubot://)、Services
│   ├── AppIcon.png / AppIcon.icns       # Liquid Glass 鹿角气泡应用图标
│   └── Localization/{zh-Hans,en}.lproj/ # 原生系统名称与 TCC 权限说明本地化
├── Sources/
│   ├── LuluBotCore/                    # 纯 Swift 业务逻辑（零 AppKit/SwiftUI 依赖）
│   │   ├── Models/                      # Bot / AgentEngine / DispatchTask / FeatureSettings / KeyboardShortcuts / MentionCapability
│   │   ├── Runtime/                     # HerdrCoreRuntime / ProcessRunner
│   │   ├── Services/                    # BotDispatcher / BotCollaboration / SubagentCoordinator / SystemActionBridge / WorkspaceProvisioner
│   │   ├── Storage/BotStore.swift       # ~/.lulubot 跨进程加锁持久化
│   │   └── Support/Localization.swift   # L(_:_:) 与 L10n 双语中心
│   ├── LuluBotApp/                     # macOS 26/27 原生桌面应用
│   │   ├── LuluBotApp.swift            # 入口、MenuBarExtra、窗口编排、快捷键分发、URL Scheme、调试路由
│   │   ├── Services/                    # AppState(+DraftAndContext/+Dispatch)、AppNotificationService、MacSystemService、PermissionCenter
│   │   └── UI/
│   │       ├── DesignSystem.swift       # 唯一视觉 Token 数据源 + PopoverEventMonitor
│   │       ├── QuickEntryView.swift     # 主窗口 & 独立 Bot 窗口壳
│   │       ├── BotRailView.swift        # 左侧常驻头像栏 & 新建 Bot 浮层
│   │       ├── QuickCommandMenu.swift   # ⌘K 更多菜单 & 快捷键一览 Sheet
│   │       ├── ChatComposerView.swift   # 底部输入胶囊、+ 菜单、@ 菜单
│   │       ├── ChatTranscriptView.swift # 高性能对话流（Equatable 历史轮次隔离）
│   │       ├── SentMessageBubbleView.swift / SubagentActivityView.swift / BotInteractionCards.swift
│   │       ├── MenuBarIcon.swift / MenuBarView.swift
│   │       └── SettingsView.swift / BotSettingsView.swift / Components.swift
│   └── LuluBotMCP/main.swift           # 注入各 Bot 的 MCP Server（协作 / 子 Agent / Mac 工具 / ai-memory）
├── Tests/LuluBotCoreTests/             # Swift Testing 41 项单元测试
└── scripts/
    ├── build-app.sh                     # Release 编译、打包 dist/LuluBot.app、固定证书签名与验签
    └── make-app-icon.sh                 # 从 AppBundle/AppIcon.png 生成完整 Retina AppIcon.icns
```

---

## 4. 用「鹿鹿」自迭代开发自己的特别注意事项（Dogfooding 守则）

1. **安全自举重启（不会杀掉自己）**
   - 你的会话托管在独立常驻进程 `herdr-core` 中。重编安装时执行 `pkill -x LuluBotApp` 只会关闭桌面 UI 壳，**不会中断正在工作的 Bot 或编码子 Agent**。
   - 重启前务必保证 `pkill -x LuluBotApp || true` 与 `open -a /Applications/LuluBot.app` 之间至少 `sleep 0.5`，避免 LaunchServices 误激活正在退出的旧进程。
2. **身份与权限零破坏红线（绝对不要随意修改）**
   - 保持 `CFBundleIdentifier = com.maskzh.LuluBot`、`CFBundleExecutable = LuluBotApp`、签名证书 `"LuluBot Local Signing"`、`HC_SESSION=lulubot`、数据目录 `~/.lulubot` 不变；否则会导致已授予的辅助功能/屏幕录制/日历/提醒事项 TCC 权限失效，或与运行中的 `herdr-core` 会话脱节。
3. **强制双语与设计系统一致性**
   - 任何新增用户可见文案**必须**使用 `L("简体中文", "English")` 包裹；若新增静态缓存或 `Equatable` 视图，需确保切换语言时能即时刷新。
   - 所有间距、圆角、描边、动效、颜色引用 `DesignSystem.swift`；聊天根视图禁加全局 `.tint(BrandTheme.accent)`；按钮/菜单项文案不加省略号 `…`；浮动菜单统一复用 `PopoverEventMonitor`。
4. **编码子 Agent 协作建议**
   - 当需求涉及跨多文件重构或独立模块开发时，主 Bot 可通过 `subagent_start` 在 `/Users/zyc/Workspaces/maskzh/lulubot` 下拉起编码子 Agent 并行执行，但不要让多个子 Agent 同时编辑同一文件；完工后主 Bot 统一跑全量 `swift test`、Release 打包安装并视觉验收。

---

## 5. 标准开发、测试与视觉验收命令

```bash
# 1. 运行全量单元测试（要求 100% 通过且零 Swift 6 告警）
SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk swift test

# 2. 若修改了 AppBundle/AppIcon.png，先重新生成 .icns
./scripts/make-app-icon.sh

# 3. 编译并签名 Release 版 dist/LuluBot.app
SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk ./scripts/build-app.sh release

# 4. 安装到 /Applications/LuluBot.app 并重启验证
pkill -x LuluBotApp || true
sleep 0.5
rm -rf /Applications/LuluBot.app
cp -R dist/LuluBot.app /Applications/LuluBot.app
open -a /Applications/LuluBot.app
sleep 1
pgrep -l LuluBotApp
```

### UI 离屏截图回归验收（推荐在改 UI / 多语言后执行）
可使用独立临时数据目录（不污染 `~/.lulubot`）配合 `LULUBOT_DEBUG_UI=1` 触发各界面路由并离屏截图：
- 支持路由：`chat` / `more` / `add-menu` / `mention` / `shortcuts` / `bot` / `settings-general` / `settings-capabilities` / `settings-agents` / `snapshot-<tag>`
- 通过分布式通知 `com.maskzh.LuluBot.debugRoute` 触发，`LULUBOT_SNAPSHOT_DIR` 指定 PNG 输出目录；验收完毕后清理临时目录并重新 `open -a /Applications/LuluBot.app`。

---

## 6. 后续可探索的迭代方向（仅供参考，以用户新需求为准）

- **对话与历史增强**：支持聊天记录搜索、导出，或在长对话中感知底层 Agent 自动上下文压缩并给出轻量提示。
- **子 Agent 体验进阶**：子 Agent 完成后的结构化摘要卡片、diff 快捷预览或工作目录状态角标。
- **多语言与细节打磨**：持续补齐中英文排版边界（如窄窗口、长名称截断检查）及按需扩展更多语言。
- **稳定性与自检**：补充更多端到端集成测试，保持单文件 ~500 行以内的清晰模块边界。
