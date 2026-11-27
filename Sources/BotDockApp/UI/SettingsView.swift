import BotDockCore
import SwiftUI

/// Raycast 风格的功能开关与前提配置面板：前提（API Key / 系统权限）未满足时自动显示为关闭
struct SettingsView: View {
    @Bindable var state: AppState
    let onClose: () -> Void

    @State private var apiKeyInput: String = ""
    @State private var baseURLInput: String = DeepSeekToolsConfig.defaultBaseURL
    @State private var savedBanner: String?

    var body: some View {
        let features = state.effectiveFeatures

        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("功能开关与能力配置")
                        .font(.title3.weight(.semibold))
                    Text("参考 Raycast：缺少必要 API Key 或系统权限的功能将自动保持关闭")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("刷新权限状态") {
                    state.refreshPermissions()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            Form {
                Section("系统界面上下文采集") {
                    FeatureToggleRow(
                        title: "选中文本捕获",
                        subtitle: "自动获取当前 App 选中的文本",
                        status: features.selectionCapture,
                        isOn: binding(\.enableSelectionCapture),
                        actionLabel: "授权辅助功能"
                    ) {
                        _ = AccessibilityCapturer.isAccessibilityTrusted(prompt: true)
                    }

                    FeatureToggleRow(
                        title: "无感 ⌘C 选区回退",
                        subtitle: "AX 拿不到 Electron/WebView 选区时用剪贴板快照兜底",
                        status: features.clipboardFallback,
                        isOn: binding(\.enableClipboardFallback)
                    )

                    FeatureToggleRow(
                        title: "界面结构树 (AX Tree)",
                        subtitle: "提取前景窗口语义结构（自动唤醒 Electron 无障碍）",
                        status: features.axTree,
                        isOn: binding(\.enableAXTree),
                        actionLabel: "授权辅助功能"
                    ) {
                        _ = AccessibilityCapturer.isAccessibilityTrusted(prompt: true)
                    }

                    FeatureToggleRow(
                        title: "浏览器当前页面 URL",
                        subtitle: "支持 Safari / Chrome / Arc / Edge / Brave",
                        status: features.browserURL,
                        isOn: binding(\.enableBrowserURL)
                    )

                    FeatureToggleRow(
                        title: "Finder 选中文件",
                        subtitle: "自动附带当前 Finder 选中的文件路径",
                        status: features.finderFiles,
                        isOn: binding(\.enableFinderFiles)
                    )
                }

                Section("视觉、附件与语音入口") {
                    FeatureToggleRow(
                        title: "窗口与框选截图",
                        subtitle: "支持整窗截图与交互式框选截图",
                        status: features.screenshot,
                        isOn: binding(\.enableScreenshot),
                        actionLabel: "授权屏幕录制"
                    ) {
                        ScreenCapturer.requestScreenRecordingPermission()
                    }

                    FeatureToggleRow(
                        title: "粘贴与拖拽附件",
                        subtitle: "浮窗支持拖入文件/图片/链接或 ⇧⌘V 粘贴剪贴板",
                        status: features.attachments,
                        isOn: binding(\.enableAttachments)
                    )

                    FeatureToggleRow(
                        title: "DeepSeek OCR 识别",
                        subtitle: "优先使用 DeepSeek /v1/tools/ocr 识别截图与文档",
                        status: features.deepSeekOCR,
                        isOn: binding(\.enableDeepSeekOCR)
                    )

                    FeatureToggleRow(
                        title: "Apple Vision 本地离线 OCR",
                        subtitle: "未配置 DeepSeek 或离线时的零配置截图文字兜底",
                        status: features.localVisionOCR,
                        isOn: binding(\.enableLocalVisionOCR)
                    )

                    FeatureToggleRow(
                        title: "DeepSeek 语音输入 (ASR)",
                        subtitle: "通过麦克风录音并调用 /v1/tools/asr 转写为指令",
                        status: features.voiceInput,
                        isOn: binding(\.enableVoiceInput)
                    )
                }

                Section("DeepSeek API（配置后自动解锁 OCR 与语音输入）") {
                    SecureField("DEEPSEEK_API_KEY (sk-...)", text: $apiKeyInput)
                    TextField("Base URL", text: $baseURLInput)
                    HStack {
                        if let savedBanner {
                            Text(savedBanner)
                                .font(.caption)
                                .foregroundStyle(.green)
                        }
                        Spacer()
                        Button("保存 DeepSeek 配置") {
                            let config = DeepSeekToolsConfig(
                                apiKey: apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines),
                                baseURL: baseURLInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                    ? DeepSeekToolsConfig.defaultBaseURL
                                    : baseURLInput.trimmingCharacters(in: .whitespacesAndNewlines)
                            )
                            state.updateDeepSeekConfig(config)
                            savedBanner = config.isConfigured ? "已保存，DeepSeek 能力已解锁" : "已清空 Key，相关能力已自动关闭"
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("完成") { onClose() }
                    .keyboardShortcut(.escape, modifiers: [])
            }
        }
        .padding(16)
        .frame(width: 560, height: 640)
        .onAppear {
            apiKeyInput = state.deepSeekConfig.apiKey
            baseURLInput = state.deepSeekConfig.baseURL
            state.refreshPermissions()
        }
    }

    private func binding(_ keyPath: WritableKeyPath<FeatureSettings, Bool>) -> Binding<Bool> {
        Binding(
            get: { state.featureSettings[keyPath: keyPath] },
            set: { newValue in
                var updated = state.featureSettings
                updated[keyPath: keyPath] = newValue
                state.updateFeatureSettings(updated)
            }
        )
    }
}

/// 单条能力开关行：前提未满足时强制显示关闭并说明原因
private struct FeatureToggleRow: View {
    let title: String
    let subtitle: String
    let status: FeatureStatus
    @Binding var isOn: Bool
    var actionLabel: String? = nil
    var onAction: (() -> Void)? = nil

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.callout.weight(.medium))
                    if let reason = status.unavailableReason {
                        Text("已关闭 · \(reason)")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Color.orange.opacity(0.12), in: Capsule())
                    }
                }
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if !status.isAvailable, let actionLabel, let onAction {
                Button(actionLabel, action: onAction)
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
            }

            Toggle(
                "",
                isOn: status.isAvailable ? $isOn : .constant(false)
            )
            .labelsHidden()
            .toggleStyle(.switch)
            .disabled(!status.isAvailable)
        }
    }
}
