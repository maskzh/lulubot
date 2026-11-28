import AgentBotCore
import SwiftUI

enum SettingsSection: String, CaseIterable, Identifiable, Hashable {
    case general
    case agents
    case capabilities

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return "通用"
        case .agents: return "外部 Agent"
        case .capabilities: return "上下文与能力"
        }
    }

    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .agents: return "terminal"
        case .capabilities: return "at"
        }
    }
}

@MainActor
@Observable
final class SettingsNavigationState {
    var selection: SettingsSection = .general
}

/// 原生顶部纯图标分页模式应用设置：居中 Liquid Glass 图标标签（悬停显示标题）+ 顶部柔和模糊渐隐
struct SettingsView: View {
    @Bindable var state: AppState
    @Bindable var navState: SettingsNavigationState

    var body: some View {
        Group {
            switch navState.selection {
            case .general:
                generalForm
            case .agents:
                ExternalAgentsForm(state: state)
            case .capabilities:
                capabilitiesForm
            }
        }
        .scrollEdgeEffectStyle(.soft, for: .all)
        .overlay(alignment: .top) {
            LinearGradient(
                stops: [
                    .init(color: Color(nsColor: .windowBackgroundColor).opacity(0.96), location: 0),
                    .init(color: Color(nsColor: .windowBackgroundColor).opacity(0.75), location: 0.55),
                    .init(color: Color(nsColor: .windowBackgroundColor).opacity(0), location: 1)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: 58)
            .ignoresSafeArea(edges: .top)
            .allowsHitTesting(false)
        }
        .background(.windowBackground)
        .toolbar(removing: .title)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("设置分区", selection: $navState.selection) {
                    ForEach(SettingsSection.allCases) { section in
                        Label(section.title, systemImage: section.symbol)
                            .help(section.title)
                            .tag(section)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
        }
        .onAppear { state.permissions.beginMonitoring() }
        .onDisappear { state.permissions.endMonitoring() }
    }

    // MARK: - 通用

    private var generalForm: some View {
        Form {
            Section("启动与快捷键") {
                LaunchAtLoginRow(systemService: state.systemService)
                LabeledContent("打开聊天窗口") {
                    HotKeyRecorder(state: state)
                }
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
                featureToggle("框选截图", "交互式框选屏幕区域，截图直接交给 Agent", \.enableScreenshot, f.screenshot)
                featureToggle("读取剪贴板", "读取剪贴板文字、图片或文件（支持 ⌘V 与 @剪贴板）", \.enableAttachments, f.attachments)
                featureToggle("读取选中文字", "唤起时或通过 @选中文本 读取前台 App 选中的文字", \.enableSelectionCapture, f.selectionCapture)
                featureToggle("无感 ⌘C 选区回退", "Electron / WebView 不暴露选区时用剪贴板快照兜底", \.enableClipboardFallback, f.clipboardFallback)
            }

            Section {
                onDemandCapabilityToggle(
                    "Apple 提醒事项",
                    subtitle: f.reminders.isAvailable
                        ? "允许 Bot 查看、新建和完成提醒事项，并支持 @待办提醒"
                        : "未授权，开启后首次调用将按需弹窗请求「提醒事项」权限",
                    keyPath: \.enableReminders
                )
                onDemandCapabilityToggle(
                    "Apple 日历",
                    subtitle: f.calendar.isAvailable
                        ? "允许 Bot 查询和创建日程安排，并支持 @近期日程"
                        : "未授权，开启后首次调用将按需弹窗请求「日历」权限",
                    keyPath: \.enableCalendar
                )
                onDemandCapabilityToggle(
                    "Apple 备忘录",
                    subtitle: "允许 Bot 搜索和新建 Apple 备忘录（首次调用请求自动化权限）",
                    keyPath: \.enableNotes
                )
                onDemandCapabilityToggle(
                    "Apple 快捷指令",
                    subtitle: "允许 Bot 列出并运行本机「快捷指令」",
                    keyPath: \.enableShortcuts
                )
                onDemandCapabilityToggle(
                    "系统通知与控制",
                    subtitle: "允许 Bot 发送 macOS 系统通知、读写剪贴板以及打开应用或链接",
                    keyPath: \.enableSystemControl
                )
            } header: {
                Text("Mac 与 Apple 工具")
            } footer: {
                Text("所有 Mac 工具通过内置 agentbot MCP 提供给 Bot，也支持通过 URL Scheme（agentbot://）从快捷指令或其他应用唤起。")
            }
        }
        .formStyle(.grouped)
    }

    private func onDemandCapabilityToggle(
        _ title: String,
        subtitle: String,
        keyPath: WritableKeyPath<FeatureSettings, Bool>
    ) -> some View {
        Toggle(isOn: Binding(
            get: { state.featureSettings[keyPath: keyPath] },
            set: { newValue in
                var updated = state.featureSettings
                updated[keyPath: keyPath] = newValue
                state.updateFeatureSettings(updated)
            }
        )) {
            Text(title)
            Text(subtitle)
        }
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
}

private struct LaunchAtLoginRow: View {
    let systemService: MacSystemService
    @State private var enabled = false
    @State private var errorMessage: String?

    var body: some View {
        Toggle(isOn: Binding(
            get: { enabled },
            set: { newValue in
                do {
                    try systemService.setLaunchAtLogin(newValue)
                    enabled = systemService.isLaunchAtLoginEnabled
                    errorMessage = nil
                } catch {
                    enabled = systemService.isLaunchAtLoginEnabled
                    errorMessage = "设置失败：\(error.localizedDescription)"
                }
            }
        )) {
            Text("登录时自动启动")
            if let errorMessage {
                Text(errorMessage).foregroundStyle(.orange)
            }
        }
        .onAppear { enabled = systemService.isLaunchAtLoginEnabled }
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
            ForEach(visibleAgents) { agent in
                ExternalAgentSection(state: state, agent: agent)
            }
            Section {
                Button("添加 Agent…") {
                    let id = "agent-\(UUID().uuidString.prefix(6).lowercased())"
                    state.updateAgent(ExternalAgent(id: id, name: "新 Agent", command: [""], integration: .codex))
                }
            } footer: {
                Text("Agent 在 herdr 终端中常驻运行。会话状态（处理中、等待你回答或授权）由 Agent 自己通过 OSC 7501 上报给 herdr；不上报的 Agent 只显示「运行中」。")
            }
        }
        .formStyle(.grouped)
    }

    /// 未安装的内置 Agent 不显示；自己添加或改过配置的始终显示，便于修正命令
    private var visibleAgents: [ExternalAgent] {
        state.agents.filter { agent in
            agent.isInstalled || !ExternalAgent.builtins.contains(agent)
        }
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
            HStack(spacing: 8) {
                AgentBrandIcon(agent: agent, size: 18)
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
