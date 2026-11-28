import AgentBotCore
import SwiftUI
import UserNotifications

enum SettingsSection: String, CaseIterable, Identifiable, Hashable {
    case general
    case agents
    case capabilities

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return "通用"
        case .agents: return "外部 Agent"
        case .capabilities: return "能力"
        }
    }

    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .agents: return "terminal"
        case .capabilities: return "at"
        }
    }

    var selectedSymbol: String {
        switch self {
        case .general: return "gearshape.fill"
        case .agents: return "terminal.fill"
        case .capabilities: return "at"
        }
    }
}

@MainActor
@Observable
final class SettingsNavigationState {
    var selection: SettingsSection = .general
}

/// 原生顶部纯图标分页模式应用设置：居中 Liquid Glass 图标标签（选中态品牌色图标 + 悬停标题）+ 顶部柔和渐隐
struct SettingsView: View {
    @Bindable var state: AppState
    @Bindable var navState: SettingsNavigationState
    @Namespace private var tabNamespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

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
            TopEdgeFadeOverlay()
        }
        .overlay(alignment: .top) {
            settingsTabBar
                .padding(.top, WindowLayout.edgeVerticalInset)
                .ignoresSafeArea(.container, edges: .top)
        }
        .background(.windowBackground)
        .tint(BrandTheme.accent)
        .toolbar(removing: .title)
        .onAppear {
            state.permissions.beginMonitoring()
            Task { await state.notifications.refreshAuthorizationStatus() }
        }
        .onDisappear { state.permissions.endMonitoring() }
    }

    /// 居中 Liquid Glass 纯图标分段标签：未选中保持中性线框图标，选中态采用品牌色实心图标 + 同心柔和底衬
    private var settingsTabBar: some View {
        HStack(spacing: DS.Spacing.xxs) {
            ForEach(Array(SettingsSection.allCases.enumerated()), id: \.element.id) { index, section in
                let isSelected = navState.selection == section
                Button {
                    withAnimation(DS.Motion.resolve(DS.Motion.standard, reduceMotion: reduceMotion)) {
                        navState.selection = section
                    }
                } label: {
                    Image(systemName: isSelected ? section.selectedSymbol : section.symbol)
                        .font(.callout.weight(isSelected ? .semibold : .regular))
                        .foregroundStyle(isSelected ? BrandTheme.accent : .primary.opacity(0.7))
                        .frame(width: DS.Control.tabItemWidth, height: DS.Control.tabItemHeight)
                        .background {
                            if isSelected {
                                Capsule()
                                    .fill(DS.Surface.tabPillFill)
                                    .matchedGeometryEffect(id: "settings-tab-selection", in: tabNamespace)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(section.title)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .help("\(section.title) (⌘\(index + 1))")
            }
        }
        .padding(.horizontal, DS.Control.tabBarHorizontalPadding)
        .frame(height: WindowLayout.controlHeight)
        .glassEffect(.regular.interactive(), in: .capsule)
    }

    // MARK: - 通用

    private var generalForm: some View {
        Form {
            Section("启动与快捷键") {
                LaunchAtLoginRow(systemService: state.systemService)
                LabeledContent {
                    HotKeyRecorder(state: state)
                } label: {
                    HStack(spacing: 8) {
                        Image(nsImage: NSApp.applicationIconImage)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 20, height: 20)
                        Text("打开主窗口")
                    }
                }
                ForEach(state.bots) { bot in
                    LabeledContent {
                        BotHotKeyRecorder(state: state, bot: bot)
                    } label: {
                        HStack(spacing: 8) {
                            BotAvatar(bot: bot, size: 20)
                            Text("打开「\(bot.name)」")
                        }
                    }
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
                NotificationPermissionRow(notifications: state.notifications)
            } header: {
                Text("系统权限")
            } footer: {
                Text("若系统设置中已开启仍显示未授权，点按「重置」后重新开启。")
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - 能力

    private var capabilitiesForm: some View {
        let f = state.effectiveFeatures
        return Form {
            Section("屏幕与输入") {
                featureToggle("框选截图", "框选屏幕区域并附入对话", \.enableScreenshot, f.screenshot)
                featureToggle("读取剪贴板", "粘贴或通过「+」附入剪贴板内容", \.enableAttachments, f.attachments)
                featureToggle("读取选中文字", "唤起时自动读取前台应用选中的文字", \.enableSelectionCapture, f.selectionCapture)
            }

            Section {
                onDemandCapabilityToggle(
                    "提醒事项",
                    subtitle: f.reminders.isAvailable
                        ? "查看、新建与完成提醒事项"
                        : "首次使用时将请求「提醒事项」权限",
                    keyPath: \.enableReminders
                )
                onDemandCapabilityToggle(
                    "日历",
                    subtitle: f.calendar.isAvailable
                        ? "查询与创建日程安排"
                        : "首次使用时将请求「日历」权限",
                    keyPath: \.enableCalendar
                )
                onDemandCapabilityToggle(
                    "备忘录",
                    subtitle: "搜索与新建备忘录",
                    keyPath: \.enableNotes
                )
                onDemandCapabilityToggle(
                    "快捷指令",
                    subtitle: "列出并运行本机快捷指令",
                    keyPath: \.enableShortcuts
                )
                onDemandCapabilityToggle(
                    "系统控制",
                    subtitle: "剪贴板读写与打开应用或链接",
                    keyPath: \.enableSystemControl
                )
            } header: {
                Text("Apple 与系统工具")
            } footer: {
                Text("在对话中输入 @ 可直接提及以上能力，也支持通过 agentbot:// 链接唤起。")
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

private struct PermissionRowLabel: View {
    let title: String
    let subtitle: String
    let systemImage: String

    var body: some View {
        HStack(alignment: .center, spacing: DS.Spacing.md) {
            Image(systemName: systemImage)
                .font(.system(size: 16, weight: .regular))
                .frame(width: 24, height: 24, alignment: .center)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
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
                    Button("授权") { permissions.request(permission) }
                }
            }
        } label: {
            PermissionRowLabel(
                title: permission.title,
                subtitle: permission.purpose,
                systemImage: permission.systemImage
            )
        }
    }
}

private struct NotificationPermissionRow: View {
    let notifications: AppNotificationService

    var body: some View {
        LabeledContent {
            switch notifications.authorizationStatus {
            case .authorized, .provisional, .ephemeral:
                Label("已授权", systemImage: "checkmark.circle.fill")
                    .labelStyle(.iconOnly)
                    .foregroundStyle(.green)
                    .help("已授权")
            case .denied:
                Button("前往设置") {
                    notifications.openSystemNotificationSettings()
                }
            case .notDetermined:
                Button("授权") {
                    Task { await notifications.requestAuthorization() }
                }
            @unknown default:
                Button("前往设置") {
                    notifications.openSystemNotificationSettings()
                }
            }
        } label: {
            PermissionRowLabel(
                title: "通知",
                subtitle: "在后台收到 Bot 回复、问卷或阻塞提醒",
                systemImage: "bell"
            )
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
                Button("添加 Agent") {
                    let id = "agent-\(UUID().uuidString.prefix(6).lowercased())"
                    state.updateAgent(ExternalAgent(id: id, name: "新 Agent", command: [""], integration: .codex))
                }
            } footer: {
                Text("Agent 在终端中常驻运行，状态通过 OSC 7501 实时同步。")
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
            if !agent.isBuiltin {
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
            }
            let canReset = builtinDefault != nil && builtinDefault != agent
            if canReset || !agent.isBuiltin {
                HStack {
                    if let builtinDefault, canReset {
                        Button("恢复默认") { state.updateAgent(builtinDefault) }
                    }
                    if !agent.isBuiltin {
                        Button("移除", role: .destructive) { state.removeAgent(agent) }
                            .disabled(state.bots.contains { $0.agentId == agent.id })
                    }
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
            Text("命令中的 {bot_id} 会替换为 Bot ID；配置目录留空则使用默认路径。")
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
