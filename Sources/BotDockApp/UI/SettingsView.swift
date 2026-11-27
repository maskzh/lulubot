import AVFoundation
import BotDockCore
import SwiftUI

/// 设置窗口：系统标准 Settings 页签 + 分组表单；缺少前提的能力自动保持关闭
struct SettingsView: View {
    @Bindable var state: AppState

    var body: some View {
        TabView {
            Tab("通用", systemImage: "gearshape") { GeneralTab(state: state) }
            Tab("能力", systemImage: "square.grid.2x2") { FeaturesTab(state: state) }
            Tab("Bots", systemImage: "person.2") { BotsTab(state: state) }
            Tab("服务", systemImage: "key") { ServicesTab(state: state) }
        }
        .frame(width: 640, height: 520)
        .onAppear {
            state.refreshPermissions()
            // 菜单栏应用需主动激活，设置窗口才会出现在最前
            NSApp.activate()
        }
    }
}

/// 「新建 Bot」菜单项：只选择 Agent，其余由 agent 对话引导完成
struct NewBotMenuItems: View {
    let state: AppState

    var body: some View {
        ForEach(AgentEngine.allCases) { engine in
            let creatable = AppState.creatableEngines.contains(engine)
            Button {
                state.startConversationalBotCreation(engine: engine)
            } label: {
                if !creatable {
                    Text("\(engine.displayName)（即将支持）")
                } else if !state.isAgentCLIInstalled(engine) {
                    Text("\(engine.displayName)（未找到 \(engine.executableName)）")
                } else {
                    Text(engine.displayName)
                }
            }
            .disabled(!creatable || !state.isAgentCLIInstalled(engine))
        }
    }
}

// MARK: - 通用

private struct GeneralTab: View {
    let state: AppState

    var body: some View {
        Form {
            Section("快捷键") {
                LabeledContent("唤起输入浮层", value: "⌥ Space")
            }
            Section("运行时") {
                LabeledContent("herdr-core", value: runtimeText)
            }
            Section("系统权限") {
                PermissionRow(title: "辅助功能", detail: "读取选中文本与窗口结构", granted: state.prerequisites.hasAccessibilityPermission) {
                    _ = AccessibilityCapturer.isAccessibilityTrusted(prompt: true)
                }
                PermissionRow(title: "屏幕录制", detail: "窗口与框选截图，授权后需重启 BotDock", granted: state.prerequisites.hasScreenRecordingPermission) {
                    ScreenCapturer.requestScreenRecordingPermission()
                }
                PermissionRow(title: "麦克风", detail: "语音输入", granted: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized) {
                    AVCaptureDevice.requestAccess(for: .audio) { _ in
                        Task { @MainActor in state.refreshPermissions() }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private var runtimeText: String {
        if let version = state.bundledHerdrCoreVersion {
            return "内置 v\(version)"
        }
        return state.isHerdrAvailable ? "本机安装" : "未找到，使用本地单次执行"
    }
}

private struct PermissionRow: View {
    let title: String
    let detail: String
    let granted: Bool
    let request: () -> Void

    var body: some View {
        LabeledContent {
            if granted {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            } else {
                Button("授权", action: request)
            }
        } label: {
            Text(title)
            Text(detail)
        }
    }
}

// MARK: - 能力

private struct FeaturesTab: View {
    @Bindable var state: AppState

    var body: some View {
        let f = state.effectiveFeatures
        let ax: () -> Void = { _ = AccessibilityCapturer.isAccessibilityTrusted(prompt: true) }
        Form {
            Section("界面上下文") {
                row("选中文本", "呼出时自动带上当前 App 中选中的文本", \.enableSelectionCapture, f.selectionCapture, fix: ax)
                row("⌘C 选区回退", "Electron / WebView 不暴露选区时用无感复制兜底，并立即还原剪贴板", \.enableClipboardFallback, f.clipboardFallback, fix: ax)
                row("窗口界面结构", "按需提取前台窗口的无障碍语义树", \.enableAXTree, f.axTree, fix: ax)
                row("浏览器 URL", "Safari / Chrome / Arc / Edge / Brave 当前标签页", \.enableBrowserURL, f.browserURL)
                row("Finder 选中文件", "附带 Finder 当前选中的文件路径", \.enableFinderFiles, f.finderFiles)
            }
            Section("视觉与附件") {
                row("截图", "整窗截图与交互式框选截图", \.enableScreenshot, f.screenshot) {
                    ScreenCapturer.requestScreenRecordingPermission()
                }
                row("粘贴与拖拽附件", "拖入或 ⇧⌘V 粘贴文件、图片、链接", \.enableAttachments, f.attachments)
                row("本地 OCR", "Apple Vision 离线识别截图文字", \.enableLocalVisionOCR, f.localVisionOCR)
                row("DeepSeek OCR", "调用 /v1/tools/ocr 获得更准确的识别", \.enableDeepSeekOCR, f.deepSeekOCR)
            }
            Section("语音") {
                row("语音输入", "录音后调用 DeepSeek /v1/tools/asr 转写", \.enableVoiceInput, f.voiceInput)
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private func row(
        _ title: String,
        _ detail: String,
        _ keyPath: WritableKeyPath<FeatureSettings, Bool>,
        _ status: FeatureStatus,
        fix: (() -> Void)? = nil
    ) -> some View {
        Toggle(isOn: Binding(
            get: { status.isAvailable && state.featureSettings[keyPath: keyPath] },
            set: { newValue in
                var updated = state.featureSettings
                updated[keyPath: keyPath] = newValue
                state.updateFeatureSettings(updated)
            }
        )) {
            Text(title)
            if let reason = status.unavailableReason {
                Text("已自动关闭：\(reason)").foregroundStyle(.orange)
            } else {
                Text(detail)
            }
        }
        .disabled(!status.isAvailable)
        .contextMenu {
            if !status.isAvailable, let fix {
                Button("去授权", action: fix)
            }
        }
    }
}

// MARK: - Bots

private struct BotsTab: View {
    @Bindable var state: AppState
    @State private var selectedId: String?
    @State private var pendingDelete: Bot?

    var body: some View {
        NavigationSplitView {
            List(state.bots, selection: $selectedId) { bot in
                Label {
                    Text(bot.name)
                } icon: {
                    BotAvatar(bot: bot, size: 18)
                }
                .tag(bot.id)
            }
            .navigationSplitViewColumnWidth(180)
            .toolbar {
                Menu("新建 Bot", systemImage: "plus") {
                    NewBotMenuItems(state: state)
                }
            }
        } detail: {
            if let bot = state.bots.first(where: { $0.id == selectedId }) ?? state.bots.first {
                detail(bot)
            } else {
                ContentUnavailableView("还没有 Bot", systemImage: "person.2", description: Text("点击 + 选择一个 Agent，Bot 会通过对话完成创建"))
            }
        }
        .task { await state.refreshBotStates() }
        .confirmationDialog(
            "删除 Bot「\(pendingDelete?.name ?? "")」？",
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } })
        ) {
            Button("删除", role: .destructive) {
                if let bot = pendingDelete { state.deleteBot(bot) }
                pendingDelete = nil
            }
        } message: {
            Text("只移除 BotDock 中的记录，工作目录保留在磁盘上。")
        }
    }

    private func detail(_ bot: Bot) -> some View {
        Form {
            Section {
                LabeledContent {
                    HStack {
                        Button("打开终端", systemImage: "terminal") { state.openAttachInTerminal(for: bot) }
                            .help("在终端中接管会话")
                        Button("在 Finder 中显示", systemImage: "folder") {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: bot.workspacePath)])
                        }
                        .help("在 Finder 中显示工作目录")
                        Button("删除", systemImage: "trash", role: .destructive) { pendingDelete = bot }
                            .help("删除")
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                } label: {
                    Text(bot.name)
                    Text(bot.summary ?? (bot.isOnboarding ? "正在对话引导创建…" : bot.engine.displayName))
                }
            }
            Section {
                LabeledContent("Agent", value: bot.engine.displayName)
                LabeledContent("状态", value: (state.botStates[bot.id] ?? .offline).rawValue)
                LabeledContent("工作目录", value: bot.workspacePath)
                LabeledContent("记忆空间", value: bot.memoryNamespace)
                LabeledContent("会话", value: bot.herdrSessionName)
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - 服务

private struct ServicesTab: View {
    @Bindable var state: AppState
    @State private var apiKey: String = ""
    @State private var baseURL: String = DeepSeekToolsConfig.defaultBaseURL
    @State private var savedHint: String?

    var body: some View {
        Form {
            Section {
                SecureField("API Key", text: $apiKey, prompt: Text("sk-…"))
                TextField("Base URL", text: $baseURL)
            } header: {
                Text("DeepSeek")
            } footer: {
                HStack {
                    Text(savedHint ?? "配置后自动解锁 DeepSeek OCR 与语音输入；也可通过环境变量 DEEPSEEK_API_KEY 提供。")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("保存", action: save)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            apiKey = state.deepSeekConfig.apiKey
            baseURL = state.deepSeekConfig.baseURL
        }
    }

    private func save() {
        let trimmedURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let config = DeepSeekToolsConfig(
            apiKey: apiKey.trimmingCharacters(in: .whitespacesAndNewlines),
            baseURL: trimmedURL.isEmpty ? DeepSeekToolsConfig.defaultBaseURL : trimmedURL
        )
        state.updateDeepSeekConfig(config)
        savedHint = config.isConfigured ? "已保存，相关能力已解锁" : "已清空，相关能力已自动关闭"
    }
}
