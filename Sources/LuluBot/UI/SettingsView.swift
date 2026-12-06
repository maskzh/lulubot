import LuluBotCore
import LuluBotKit
import LuluBotDesign
import SwiftUI
import UserNotifications

enum SettingsSection: String, CaseIterable, Identifiable, Hashable {
    case general
    case agents
    case capabilities

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return L("通用", "General")
        case .agents: return L("外部 Agent", "Agents")
        case .capabilities: return L("能力", "Capabilities")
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
        let _ = state.featureSettings.language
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
                .hoverRow(in: Capsule(), isSelected: isSelected)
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
            Section(L("通用", "General")) {
                Picker(L("语言", "Language"), selection: Binding(
                    get: { state.featureSettings.language },
                    set: { nextLang in
                        var updated = state.featureSettings
                        updated.language = nextLang
                        state.updateFeatureSettings(updated)
                    }
                )) {
                    ForEach(AppLanguage.allCases) { lang in
                        Text(lang.displayName).tag(lang)
                    }
                }
                Picker(L("对话字号", "Chat Font Size"), selection: Binding(
                    get: { state.featureSettings.chatFontSize },
                    set: { nextSize in
                        state.setChatFontSize(nextSize)
                    }
                )) {
                    ForEach(ChatFontSize.allCases) { size in
                        Text(size.displayName).tag(size)
                    }
                }
                Picker(L("通知跳转到", "Open Notifications In"), selection: Binding(
                    get: { state.featureSettings.notificationOpensIn },
                    set: { target in
                        var updated = state.featureSettings
                        updated.notificationOpensIn = target
                        state.updateFeatureSettings(updated)
                    }
                )) {
                    ForEach(NotificationOpenTarget.allCases) { Text($0.displayName).tag($0) }
                }
                LaunchAtLoginRow(systemService: state.systemService)
                LabeledContent {
                    HotKeyRecorder(state: state)
                } label: {
                    Text(L("打开主窗口", "Open Main Window"))
                }
                ForEach(state.bots) { bot in
                    LabeledContent {
                        BotHotKeyRecorder(state: state, bot: bot)
                    } label: {
                        HStack(spacing: 8) {
                            BotAvatar(bot: bot, size: 20)
                            Text(L("打开「\(bot.name)」", "Open \"\(bot.name)\""))
                        }
                    }
                }
            }

            Section {
                ForEach(SystemPermission.allCases) { permission in
                    PermissionRow(permission: permission, permissions: state.permissions)
                }
                NotificationPermissionRow(notifications: state.notifications)
            } header: {
                Text(L("系统权限", "Permissions"))
            } footer: {
                Text(L("若系统设置中已开启仍显示未授权，点按「重置」后重新开启。", "If already enabled in System Settings but still shown as ungranted, click Reset and re-enable."))
            }

            RuntimeServerSection(state: state)
        }
        .formStyle(.grouped)
    }

    // MARK: - 能力

    private var capabilitiesForm: some View {
        let f = state.effectiveFeatures
        return Form {
            Section(L("屏幕与输入", "Screen & Input")) {
                featureToggle(L("框选截图", "Region Screenshot"), L("框选屏幕区域并附入对话", "Capture a screen region and attach it to chat"), \.enableScreenshot, f.screenshot)
                featureToggle(L("读取剪贴板", "Read Clipboard"), L("粘贴或通过「+」附入剪贴板内容", "Paste or attach clipboard content via +"), \.enableAttachments, f.attachments)
                featureToggle(L("读取选中文字", "Read Selection"), L("唤起时自动读取前台应用选中的文字", "Automatically capture selected text when invoked"), \.enableSelectionCapture, f.selectionCapture)
            }

            Section {
                onDemandCapabilityToggle(
                    L("提醒事项", "Reminders"),
                    subtitle: f.reminders.isAvailable
                        ? L("查看、新建与完成提醒事项", "View, create, and complete reminders")
                        : L("首次使用时将请求「提醒事项」权限", "Requests Reminders permission on first use"),
                    keyPath: \.enableReminders
                )
                onDemandCapabilityToggle(
                    L("日历", "Calendar"),
                    subtitle: f.calendar.isAvailable
                        ? L("查询与创建日程安排", "Query and create calendar events")
                        : L("首次使用时将请求「日历」权限", "Requests Calendar permission on first use"),
                    keyPath: \.enableCalendar
                )
                onDemandCapabilityToggle(
                    L("备忘录", "Notes"),
                    subtitle: L("搜索与新建备忘录", "Search and create Apple Notes"),
                    keyPath: \.enableNotes
                )
                onDemandCapabilityToggle(
                    L("快捷指令", "Shortcuts"),
                    subtitle: L("列出并运行本机快捷指令", "List and run local Apple Shortcuts"),
                    keyPath: \.enableShortcuts
                )
                onDemandCapabilityToggle(
                    L("系统控制", "System Control"),
                    subtitle: L("剪贴板读写与打开应用或链接", "Read/write clipboard and open apps or links"),
                    keyPath: \.enableSystemControl
                )
            } header: {
                Text(L("Apple 与系统工具", "Apple & System Tools"))
            } footer: {
                Text(L("在对话中输入 @ 可直接提及以上能力，也支持通过 lulu:// 或 lulubot:// 链接唤起。", "Type @ in chat to invoke these tools, or launch via lulu:// / lulubot:// URLs."))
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
                Text(L("已自动关闭：\(reason)", "Disabled: \(reason)"))
            } else {
                Text(subtitle)
            }
        }
        .disabled(!status.isAvailable)
    }
}

/// 运行时与后台服务
private struct RuntimeServerSection: View {
    @Bindable var state: AppState
    @State private var address = RemoteServerSettings.address ?? ""

    var body: some View {
        Section {
            LabeledContent(
                "herdr-core",
                value: state.bundledHerdrCoreVersion.map { L("内置 v\($0)", "Bundled v\($0)") }
                    ?? (state.isHerdrAvailable ? L("本机安装", "Installed") : L("本地单次执行", "Local"))
            )
            TextField(L("后台服务", "Server"), text: $address, prompt: Text(L("本机", "This Mac")))
                .onSubmit(apply)
            if state.isRemote {
                LabeledContent(L("状态", "Status")) {
                    Text(statusText)
                        .foregroundStyle(state.remoteConnected == false ? .red : .secondary)
                }
            } else {
                Toggle(L("远程访问", "Remote Access"), isOn: Binding(
                    get: { state.featureSettings.enableRemoteAccess },
                    set: { isOn in
                        var updated = state.featureSettings
                        updated.enableRemoteAccess = isOn
                        state.updateFeatureSettings(updated)
                    }
                ))
            }
        } header: {
            Text(L("运行时", "Runtime"))
        } footer: {
            Text(L(
                "后台服务：留空使用本机，或填写远程 地址:端口。远程访问：打开后手机可经 Tailscale 连接本机（端口 \(EngineProtocol.defaultPort)），不鉴权，只监听本机与 Tailscale 地址。",
                "Server: leave empty for this Mac, or enter a remote host:port. Remote Access: lets your phone connect to this Mac over Tailscale (port \(EngineProtocol.defaultPort)). There is no authentication; it only listens on this Mac and its Tailscale address."
            ))
        }
    }

    /// 留空回本机，无效地址忽略
    private func apply() {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            if state.isRemote { state.switchServer(address: nil) }
            return
        }
        guard EngineEndpoint.webSocket(parsing: trimmed, defaultPort: EngineProtocol.defaultPort) != nil else { return }
        state.switchServer(address: trimmed)
    }

    private var statusText: String {
        if let reason = state.remoteRejection { return L("被拒绝：\(reason)", "Refused: \(reason)") }
        switch state.remoteConnected {
        case true?: return L("已连接", "Connected")
        case false?: return L("连接已断开，正在重连", "Disconnected, reconnecting")
        case nil: return L("正在连接", "Connecting")
        }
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
                    errorMessage = L("设置失败：\(error.localizedDescription)", "Failed: \(error.localizedDescription)")
                }
            }
        )) {
            Text(L("登录时自动启动", "Launch at Login"))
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
                Label(L("已授权", "Granted"), systemImage: "checkmark.circle.fill")
                    .labelStyle(.iconOnly)
                    .foregroundStyle(BrandTheme.accent)
                    .help(L("已授权", "Granted"))
            case .needsRelaunch:
                Button(L("重新启动", "Relaunch")) { permissions.relaunch() }
            case .notGranted:
                HStack(spacing: 8) {
                    if permission == .accessibility || permissions.requested.contains(permission) {
                        Button(L("重置", "Reset")) { permissions.resetAndRequest(permission) }
                    }
                    Button(L("授权", "Grant")) { permissions.request(permission) }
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
                Label(L("已授权", "Granted"), systemImage: "checkmark.circle.fill")
                    .labelStyle(.iconOnly)
                    .foregroundStyle(BrandTheme.accent)
                    .help(L("已授权", "Granted"))
            case .denied:
                Button(L("前往设置", "Open Settings")) {
                    notifications.openSystemNotificationSettings()
                }
            case .notDetermined:
                Button(L("授权", "Grant")) {
                    Task { await notifications.requestAuthorization() }
                }
            @unknown default:
                Button(L("前往设置", "Open Settings")) {
                    notifications.openSystemNotificationSettings()
                }
            }
        } label: {
            PermissionRowLabel(
                title: L("通知", "Notifications"),
                subtitle: L("在后台收到 Bot 回复、问卷或阻塞提醒", "Receive background alerts for replies, questions, and prompts"),
                systemImage: "bell"
            )
        }
    }
}

// MARK: - 外部 Agent

/// 表单内右对齐输入框：占位提示自己画在输入框下层（系统占位文字在右对齐输入框聚焦后会右移、被截断）
private struct PromptedTextField: View {
    let title: String
    @Binding var text: String
    let prompt: String

    var body: some View {
        TextField(title, text: $text)
            .overlay(alignment: .trailing) {
                if text.isEmpty {
                    Text(prompt)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .allowsHitTesting(false)
                }
            }
    }
}

/// 外部 Agent：入口命令、恢复命令与接入方式都可覆盖；状态完全来自 herdr
private struct ExternalAgentsForm: View {
    @Bindable var state: AppState

    var body: some View {
        Form {
            ForEach(visibleAgents) { agent in
                ExternalAgentSection(state: state, agent: agent)
            }
            Section {
                Button(L("添加 Agent", "Add Agent")) {
                    let id = "agent-\(UUID().uuidString.prefix(6).lowercased())"
                    state.updateAgent(ExternalAgent(id: id, name: L("新 Agent", "New Agent"), command: [""], integration: .codex))
                }
            } footer: {
                Text(L("Agent 在终端中常驻运行，状态通过 OSC 7501 实时同步。", "Agents stay alive in herdr-core terminals with live OSC 7501 status sync."))
            }
        }
        .formStyle(.grouped)
    }

    /// 未安装的内置 Agent 不显示；自己添加或改过配置的始终显示，便于修正命令
    private var visibleAgents: [ExternalAgent] {
        state.agents.filter { agent in
            state.isAgentInstalled(agent) || !ExternalAgent.builtins.contains(agent)
        }
    }
}

private struct ExternalAgentSection: View {
    @Bindable var state: AppState
    let agent: ExternalAgent

    @State private var name = ""
    @State private var command = ""
    @State private var resumeCommand = ""
    @State private var version: String?

    private var builtinDefault: ExternalAgent? {
        ExternalAgent.builtins.first { $0.id == agent.id }
    }

    var body: some View {
        Section {
            if !agent.isBuiltin {
                TextField(L("名称", "Name"), text: $name)
                    .onSubmit(save)
            }
            PromptedTextField(title: L("启动命令", "Launch Command"), text: $command, prompt: L("例如 claude --permission-mode auto", "e.g. claude --permission-mode auto"))
                .onSubmit(save)
            PromptedTextField(title: L("恢复命令", "Resume Command"), text: $resumeCommand, prompt: L("留空则沿用启动命令", "Leave empty to reuse launch command"))
                .onSubmit(save)
            if !agent.isBuiltin {
                Picker(L("接入方式", "Integration"), selection: Binding(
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
                        Button(L("恢复默认", "Reset to Default")) { state.updateAgent(builtinDefault) }
                    }
                    if !agent.isBuiltin {
                        Button(L("移除", "Remove"), role: .destructive) { state.removeAgent(agent) }
                            .disabled(state.bots.contains { $0.agentId == agent.id })
                    }
                }
            }
        } header: {
            HStack(spacing: 8) {
                AgentBrandIcon(agent: agent, size: 18)
                Text(agent.name)
                Spacer()
                let isInstalled = state.isAgentInstalled(agent)
                Text(version ?? (isInstalled ? L("已安装", "Installed") : L("未找到 \(agent.executableName)", "\(agent.executableName) not found")))
                    .font(.subheadline)
                    .foregroundStyle(isInstalled ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.orange))
            }
        } footer: {
            Text(resumeNote + L("命令在你的登录 shell 中运行，可使用 alias 与函数。", "Commands run in your login shell, so aliases and functions work."))
        }
        .onAppear(perform: load)
        .onChange(of: agent) { load() }
        .task(id: agent.command) {
            let agent = agent
            version = await Task.detached { agent.installedVersion() }.value
        }
        .onDisappear(perform: save)
    }

    /// 按接入方式说明会话如何定位与恢复（单聊与各群聊各是一个会话）
    private var resumeNote: String {
        switch agent.integration {
        case .claudeCode:
            return L("{bot_id} 会替换为会话 ID（单聊与各群聊各一个），启动与恢复都按它定位会话。",
                     "{bot_id} is replaced with the session ID (one for the direct chat and one per group); launch and resume both use it. ")
        case .codex:
            return L("恢复命令里的 --last 会换成该会话记下的 ID，单聊与各群聊各恢复各的；还没记下时沿用 --last。",
                     "--last in the resume command is replaced with the recorded session ID, so direct and group chats each resume their own; until one is recorded, --last is used. ")
        case .pi:
            return L("{bot_id} 会替换为会话 ID（单聊与各群聊各一个），--session-id 按它恢复，没有就新建，启动与恢复共用一条命令。",
                     "{bot_id} is replaced with the session ID (one for the direct chat and one per group); --session-id resumes it or creates it, so launch and resume share one command. ")
        case .agy:
            return L("恢复命令里的 --continue / -c 会换成 --conversation 加该会话记下的 ID，单聊与各群聊各恢复各的；还没记下时沿用 --continue。",
                     "--continue / -c in the resume command is replaced with --conversation and the recorded session ID, so direct and group chats each resume their own; until one is recorded, --continue is used. ")
        }
    }

    private func load() {
        name = agent.name
        command = agent.command.joined(separator: " ")
        resumeCommand = agent.resumeCommand?.joined(separator: " ") ?? ""
    }

    private func save() {
        var updated = agent
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !agent.isBuiltin, !trimmedName.isEmpty { updated.name = trimmedName }
        let argv = Self.split(command)
        if !argv.isEmpty { updated.command = argv }
        let resume = Self.split(resumeCommand)
        updated.resumeCommand = resume.isEmpty ? nil : resume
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
