import BotDockCore
import SwiftUI

enum SettingsSection: String, CaseIterable, Identifiable, Hashable {
    case general
    case capabilities
    case ocr

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return "通用"
        case .capabilities: return "上下文与能力"
        case .ocr: return "OCR 服务"
        }
    }

    var symbol: String {
        switch self {
        case .general: return "gearshape"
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
