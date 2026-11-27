import AppKit
import BotDockCore
import SwiftUI

/// 应用设置窗口控制器：遵循 macOS 26/27 系统设置 / Apple Messages 规范
/// 采用原生 NavigationSplitView + 浮动半透明侧边栏 + 统一工具栏（仅负责应用级设置，Bot 专属设置由 Bot 头像进入独立面板）
@MainActor
final class SettingsWindowController {
    private var window: NSWindow?
    private let navState = SettingsNavigationState()

    func show(state: AppState, section: SettingsSection? = nil) {
        if let section {
            navState.selection = section
        }
        if window == nil {
            let controller = NSHostingController(rootView: SettingsView(state: state, navState: navState))
            let window = NSWindow(contentViewController: controller)
            window.title = "设置"
            window.level = .floating
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            window.toolbarStyle = .unified
            window.isReleasedWhenClosed = false
            window.minSize = NSSize(width: 660, height: 420)
            window.setContentSize(NSSize(width: 740, height: 500))
            window.center()
            self.window = window
        }
        state.refreshPermissions()
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    /// 切换到指定设置分区（调试验收用）
    func selectTab(_ index: Int) {
        let all = SettingsSection.allCases
        guard all.indices.contains(index) else { return }
        navState.selection = all[index]
    }
}

enum SettingsSection: String, CaseIterable, Identifiable, Hashable {
    case general
    case features
    case services

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return "通用"
        case .features: return "能力与上下文"
        case .services: return "外部服务"
        }
    }

    var symbol: String {
        switch self {
        case .general: return "gearshape.fill"
        case .features: return "sparkles"
        case .services: return "key.fill"
        }
    }

    var badgeColor: Color {
        switch self {
        case .general: return .gray
        case .features: return .blue
        case .services: return .orange
        }
    }
}

@MainActor
@Observable
final class SettingsNavigationState {
    var selection: SettingsSection = .general
}

/// 应用级设置主视图（macOS 26/27 NavigationSplitView 侧边栏 + 分组 Form）
struct SettingsView: View {
    @Bindable var state: AppState
    @Bindable var navState: SettingsNavigationState

    var body: some View {
        NavigationSplitView {
            List(selection: Binding<SettingsSection?>(
                get: { navState.selection },
                set: { if let v = $0 { navState.selection = v } }
            )) {
                Section("BotDock") {
                    ForEach(SettingsSection.allCases) { section in
                        Label {
                            Text(section.title)
                        } icon: {
                            SettingsIconBadge(symbol: section.symbol, color: section.badgeColor)
                        }
                        .tag(section)
                    }
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 185, ideal: 210, max: 240)
        } detail: {
            Group {
                switch navState.selection {
                case .general:
                    GeneralTab(state: state)
                case .features:
                    FeaturesTab(state: state)
                case .services:
                    ServicesTab(state: state)
                }
            }
            .navigationTitle(navState.selection.title)
        }
        .navigationSplitViewStyle(.balanced)
        .onAppear { state.permissions.beginMonitoring() }
        .onDisappear { state.permissions.endMonitoring() }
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
                LabeledContent("唤起聊天与快速输入", value: "⌥ Space")
            }
            Section("运行时") {
                LabeledContent("herdr-core", value: runtimeText)
            }
            Section {
                ForEach(SystemPermission.allCases) { permission in
                    PermissionRow(permission: permission, permissions: state.permissions)
                }
            } header: {
                Text("系统权限")
            } footer: {
                Text("若已在系统设置中打开「辅助功能」仍显示未授权，点击该行「重置」清除旧签名缓存后重新勾选即可。")
                    .foregroundStyle(.secondary)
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

// MARK: - 能力与上下文

private struct FeaturesTab: View {
    @Bindable var state: AppState

    var body: some View {
        let f = state.effectiveFeatures
        Form {
            let missing = SystemPermission.allCases.filter {
                $0 != .automation && $0 != .microphone && !state.permissions.isGranted($0)
            }
            if !missing.isEmpty {
                Section("需要系统权限") {
                    ForEach(missing) { permission in
                        LabeledContent {
                            HStack(spacing: 6) {
                                if permission == .accessibility || state.permissions.requested.contains(permission) {
                                    Button("重置") { state.permissions.resetAndRequest(permission) }
                                        .help("系统设置已打开但未生效时，清除旧签名记录后重新授权")
                                }
                                Button("授权") { state.permissions.request(permission) }
                                    .buttonStyle(.borderedProminent)
                            }
                        } label: {
                            Label("未授予「\(permission.title)」", systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                            Text("依赖它的能力已自动关闭，授权后自动恢复")
                        }
                    }
                }
            }
            Section("界面上下文") {
                row("选中文本", "呼出时自动带上当前 App 中选中的文本", \.enableSelectionCapture, f.selectionCapture)
                row("⌘C 选区回退", "Electron / WebView 不暴露选区时用无感复制兜底，并立即还原剪贴板", \.enableClipboardFallback, f.clipboardFallback)
                row("窗口界面结构", "按需提取前台窗口的无障碍语义树", \.enableAXTree, f.axTree)
                row("浏览器 URL", "Safari / Chrome / Arc / Edge / Brave 当前标签页", \.enableBrowserURL, f.browserURL)
                row("Finder 选中文件", "附带 Finder 当前选中的文件路径", \.enableFinderFiles, f.finderFiles)
            }
            Section("视觉与附件") {
                row("截图", "整窗截图与交互式框选截图", \.enableScreenshot, f.screenshot)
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
                Text("已自动关闭：\(reason)").foregroundStyle(.orange)
            } else {
                Text(detail)
            }
        }
        .disabled(!status.isAvailable)
    }
}

// MARK: - 外部服务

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
