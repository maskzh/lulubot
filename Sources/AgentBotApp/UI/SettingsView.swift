import AgentBotCore
import SwiftUI

enum SettingsSection: String, CaseIterable, Identifiable, Hashable {
    case general
    case agents
    case capabilities
    case ocr

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return "通用"
        case .agents: return "外部 Agent"
        case .capabilities: return "上下文与能力"
        case .ocr: return "OCR 服务"
        }
    }

    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .agents: return "terminal"
        case .capabilities: return "at"
        case .ocr: return "text.viewfinder"
        }
    }
}

@MainActor
@Observable
final class SettingsNavigationState {
    var selection: SettingsSection = .general
}

/// 极简原生应用设置：标准 NavigationSplitView + List(.sidebar) + Form(.grouped)
struct SettingsView: View {
    @Bindable var state: AppState
    @Bindable var navState: SettingsNavigationState

    private var selectionBinding: Binding<SettingsSection?> {
        Binding(
            get: { navState.selection },
            set: { if let v = $0 { navState.selection = v } }
        )
    }

    var body: some View {
        NavigationSplitView(columnVisibility: .constant(.all)) {
            List(SettingsSection.allCases, selection: selectionBinding) { section in
                Label(section.title, systemImage: section.symbol)
                    .tag(section)
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 180, ideal: 200, max: 220)
            .toolbar(removing: .sidebarToggle)
        } detail: {
            Group {
                switch navState.selection {
                case .general:
                    generalForm
                case .agents:
                    ExternalAgentsForm(state: state)
                case .capabilities:
                    capabilitiesForm
                case .ocr:
                    ocrForm
                }
            }
            .navigationTitle(navState.selection.title)
        }
        .onAppear { state.permissions.beginMonitoring() }
        .onDisappear { state.permissions.endMonitoring() }
    }

    // MARK: - 通用

    private var generalForm: some View {
        Form {
            Section("快捷键") {
                LabeledContent("打开聊天窗口", value: "⌥Space")
                LabeledContent("发送", value: "↩")
                LabeledContent("换行", value: "⇧↩")
                LabeledContent("技能与上下文", value: "@")
            }

            Section("运行时") {
                LabeledContent(
                    "herdr-core",
                    value: state.bundledHerdrCoreVersion.map { "内置 v\($0)" }
                        ?? (state.isHerdrAvailable ? "本机安装" : "本地单次执行")
                )
            }

            Section {
                ForEach(SystemPermission.allCases) { permission in
                    PermissionRow(permission: permission, permissions: state.permissions)
                }
            } header: {
                Text("系统权限")
            } footer: {
                Text("如果系统设置中已打开开关但这里仍显示未授权，点按「重置」后重新打开开关。")
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - 上下文与能力

    private var capabilitiesForm: some View {
        let f = state.effectiveFeatures
        return Form {
            Section("核心上下文") {
                featureToggle("框选截图 + OCR", "交互式框选屏幕区域并自动识别文字", \.enableScreenshot, f.screenshot)
                featureToggle("读取剪贴板", "读取剪贴板文字、图片或文件（支持 ⌘V 与 @剪贴板）", \.enableAttachments, f.attachments)
                featureToggle("读取选中文字", "唤起时或通过 @选中文本 读取前台 App 选中的文字", \.enableSelectionCapture, f.selectionCapture)
                featureToggle("无感 ⌘C 选区回退", "Electron / WebView 不暴露选区时用剪贴板快照兜底", \.enableClipboardFallback, f.clipboardFallback)
            }

            Section("文字识别 (OCR)") {
                featureToggle("Apple Vision 本地离线 OCR", "零配置离线识别截图与剪贴板图片文字", \.enableLocalVisionOCR, f.localVisionOCR)
                featureToggle("DeepSeek 云端 OCR", "配置 API Key 后优先使用云端高精度识别", \.enableDeepSeekOCR, f.deepSeekOCR)
            }
        }
        .formStyle(.grouped)
    }

    private func featureToggle(
        _ title: String,
        _ subtitle: String,
        _ keyPath: WritableKeyPath<FeatureSettings, Bool>,
        _ status: FeatureStatus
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
                Text("已自动关闭：\(reason)")
            } else {
                Text(subtitle)
            }
        }
        .disabled(!status.isAvailable)
    }

    // MARK: - OCR 服务

    private var ocrForm: some View {
        DeepSeekOCRSectionView(state: state)
    }
}

/// DeepSeek OCR 配置：修改即保存，与系统设置一致不设「保存」按钮
private struct DeepSeekOCRSectionView: View {
    @Bindable var state: AppState
    @State private var apiKey = ""
    @State private var baseURL = DeepSeekToolsConfig.defaultBaseURL

    var body: some View {
        Form {
            Section {
                SecureField("API Key", text: $apiKey, prompt: Text("sk-…"))
                TextField("Base URL", text: $baseURL, prompt: Text(DeepSeekToolsConfig.defaultBaseURL))
            } header: {
                Text("DeepSeek OCR")
            } footer: {
                Text(state.deepSeekConfig.isConfigured
                    ? "已启用。识别失败时自动回退到本机 Apple Vision。"
                    : "可选。未配置时使用本机 Apple Vision 离线识别，也可通过环境变量 DEEPSEEK_API_KEY 提供。")
            }
        }
        .formStyle(.grouped)
        .onAppear {
            apiKey = state.deepSeekConfig.apiKey
            baseURL = state.deepSeekConfig.baseURL
        }
        .onChange(of: apiKey) { save() }
        .onChange(of: baseURL) { save() }
    }

    private func save() {
        let trimmedURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let config = DeepSeekToolsConfig(
            apiKey: apiKey.trimmingCharacters(in: .whitespacesAndNewlines),
            baseURL: trimmedURL.isEmpty ? DeepSeekToolsConfig.defaultBaseURL : trimmedURL
        )
        guard config != state.deepSeekConfig else { return }
        state.updateDeepSeekConfig(config)
    }
}

private struct PermissionRow: View {
    let permission: SystemPermission
    let permissions: PermissionCenter

    var body: some View {
        LabeledContent {
            switch permissions.state(permission) {
            case .granted:
                Label("已授权", systemImage: "checkmark.circle.fill")
                    .labelStyle(.iconOnly)
                    .foregroundStyle(.green)
                    .help("已授权")
            case .needsRelaunch:
                Button("重新启动") { permissions.relaunch() }
            case .notGranted:
                HStack(spacing: 8) {
                    if permission == .accessibility || permissions.requested.contains(permission) {
                        Button("重置") { permissions.resetAndRequest(permission) }
                    }
                    Button("授权…") { permissions.request(permission) }
                }
            }
        } label: {
            Label {
                Text(permission.title)
                Text(permission.purpose)
            } icon: {
                Image(systemName: permission.systemImage)
            }
        }
    }
}

// MARK: - 外部 Agent

/// 外部 Agent：入口命令、恢复命令、配置目录与接入方式都可覆盖；状态完全来自 herdr
private struct ExternalAgentsForm: View {
    @Bindable var state: AppState

    var body: some View {
        Form {
            ForEach(state.agents) { agent in
                ExternalAgentSection(state: state, agent: agent)
            }
            Section {
                Button("添加 Agent…") {
                    let id = "agent-\(UUID().uuidString.prefix(6).lowercased())"
                    state.updateAgent(ExternalAgent(id: id, name: "新 Agent", command: [""], integration: .generic))
                }
            } footer: {
                Text("Agent 在 herdr 终端中常驻运行。会话状态（处理中、等待你回答或授权）由 Agent 自己通过 OSC 7501 上报给 herdr；不上报的 Agent 只显示「运行中」。")
            }
        }
        .formStyle(.grouped)
    }
}

private struct ExternalAgentSection: View {
    @Bindable var state: AppState
    let agent: ExternalAgent

    @State private var name = ""
    @State private var command = ""
    @State private var resumeCommand = ""
    @State private var configDir = ""
    @State private var version: String?

    private var builtinDefault: ExternalAgent? {
        ExternalAgent.builtins.first { $0.id == agent.id }
    }

    var body: some View {
        Section {
            if !agent.isBuiltin {
                TextField("名称", text: $name)
                    .onSubmit(save)
            }
            TextField("启动命令", text: $command, prompt: Text("例如 claude --permission-mode auto"))
                .onSubmit(save)
            TextField("恢复命令", text: $resumeCommand, prompt: Text("留空则沿用启动命令"))
                .onSubmit(save)
            TextField("配置目录", text: $configDir, prompt: Text(defaultConfigDirHint))
                .onSubmit(save)
            Picker("接入方式", selection: Binding(
                get: { agent.integration },
                set: { newValue in
                    var updated = agent
                    updated.integration = newValue
                    state.updateAgent(updated)
                }
            )) {
                ForEach(AgentIntegration.allCases) { Text($0.title).tag($0) }
            }
            .disabled(agent.isBuiltin)
            HStack {
                if let builtinDefault, builtinDefault != agent {
                    Button("恢复默认") { state.updateAgent(builtinDefault) }
                }
                if !agent.isBuiltin {
                    Button("移除", role: .destructive) { state.removeAgent(agent) }
                        .disabled(state.bots.contains { $0.agentId == agent.id })
                }
            }
        } header: {
            HStack {
                Text(agent.name)
                Spacer()
                Text(version ?? (agent.isInstalled ? "已安装" : "未找到 \(agent.executableName)"))
                    .foregroundStyle(agent.isInstalled ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
            }
        } footer: {
            Text("命令中的 {bot_id} 会替换为 Bot 的 ID。配置目录留空时使用 Agent 的默认位置\(agent.integration == .claudeCode ? "（指定后通过 CLAUDE_CONFIG_DIR 传入）" : agent.integration == .codex ? "（指定后通过 CODEX_HOME 传入）" : "")。")
        }
        .onAppear(perform: load)
        .onChange(of: agent) { load() }
        .task(id: agent.command) {
            let agent = agent
            version = await Task.detached { agent.installedVersion() }.value
        }
        .onDisappear(perform: save)
    }

    private var defaultConfigDirHint: String {
        switch agent.integration {
        case .claudeCode: return "~/.claude"
        case .codex: return "~/.codex"
        case .agy: return "~/.gemini"
        case .generic: return "无"
        }
    }

    private func load() {
        name = agent.name
        command = agent.command.joined(separator: " ")
        resumeCommand = agent.resumeCommand?.joined(separator: " ") ?? ""
        configDir = agent.configDir ?? ""
    }

    private func save() {
        var updated = agent
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !agent.isBuiltin, !trimmedName.isEmpty { updated.name = trimmedName }
        let argv = Self.split(command)
        if !argv.isEmpty { updated.command = argv }
        let resume = Self.split(resumeCommand)
        updated.resumeCommand = resume.isEmpty ? nil : resume
        let dir = configDir.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.configDir = dir.isEmpty ? nil : dir
        guard updated != agent else { return }
        state.updateAgent(updated)
    }

    /// 按空白拆分命令，支持用引号包住含空格的参数
    static func split(_ command: String) -> [String] {
        var result: [String] = []
        var current = ""
        var quote: Character?
        for char in command {
            if let q = quote {
                if char == q { quote = nil } else { current.append(char) }
            } else if char == "\"" || char == "'" {
                quote = char
            } else if char.isWhitespace {
                if !current.isEmpty { result.append(current); current = "" }
            } else {
                current.append(char)
            }
        }
        if !current.isEmpty { result.append(current) }
        return result
    }
}
