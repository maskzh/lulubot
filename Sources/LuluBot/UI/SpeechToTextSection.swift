import LuluBotCore
import LuluBotDesign
import LuluBotKit
import SwiftUI

/// 服务设置里的语音转文字提供商：单选 DeepSeek 或 Magpie，两者都可覆盖 Base URL，各自配置持久保存，切换不用重填（密钥只由 server 保存，界面只显示状态）
struct SpeechToTextSection: View {
    @Bindable var state: AppState
    @State private var baseURLInput = ""
    @State private var key = ""
    @State private var status: SecretStatus?
    @State private var feedback: SaveFeedback?
    @State private var isSaving = false
    @FocusState private var focusedField: Field?

    private enum Field: Hashable {
        case baseURL
        case key
    }

    private enum SaveFeedback: Equatable {
        case success(String)
        case failure(String)
    }

    private var provider: SpeechToTextProvider { state.serverSettings.speechToTextProvider }

    private var secretName: String {
        provider == .deepseek ? SecretName.deepseekAPIKey : SecretName.magpieAPIKey
    }

    private var trimmedBaseURL: String { baseURLInput.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedKey: String { key.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var usesEnvironment: Bool { status?.source == .environment }

    private func providerTitle(_ provider: SpeechToTextProvider) -> String {
        switch provider {
        case .deepseek: return "DeepSeek"
        case .magpie: return "Magpie"
        }
    }

    private func savedBaseURL(in settings: ServerSettings, provider: SpeechToTextProvider) -> String {
        provider == .deepseek ? settings.speechToTextDeepSeekBaseURL : settings.speechToTextMagpieBaseURL
    }

    private func baseURLPlaceholder(_ provider: SpeechToTextProvider) -> String {
        switch provider {
        case .deepseek: return "https://api.deepseek.com/v1"
        case .magpie: return "http://127.0.0.1:3425/v1"
        }
    }

    /// 状态写在占位文字里，省掉单独的状态行
    private var keyPrompt: String {
        guard let status else { return L("读取中…", "Loading…") }
        let envName = provider == .deepseek ? SecretName.deepseekAPIKey : SecretName.magpieAPIKey
        if usesEnvironment { return L("使用环境变量 \(envName)", "Using \(envName) environment variable") }
        if status.isConfigured { return L("已保存 · 输入新值覆盖", "Saved · type a new key to replace") }
        if provider == .magpie { return L("选填 · 输入 API Key", "Optional · enter API Key") }
        return L("未配置 · 输入 API Key", "Not set · enter API Key")
    }

    var body: some View {
        Section {
            Picker(L("提供商", "Provider"), selection: Binding(
                get: { provider },
                set: { next in
                    saveSettings()
                    var updated = state.serverSettings
                    updated.speechToTextProvider = next
                    state.updateServerSettings(updated)
                }
            )) {
                ForEach(SpeechToTextProvider.allCases) { option in
                    Text(providerTitle(option)).tag(option)
                }
            }

            TextField(L("Base URL", "Base URL"), text: $baseURLInput, prompt: Text(baseURLPlaceholder(provider)))
                .focused($focusedField, equals: .baseURL)
                .onSubmit(saveSettings)

            LabeledContent("API Key") {
                HStack(spacing: DS.Spacing.sm) {
                    SecureField("API Key", text: $key, prompt: Text(keyPrompt))
                        .labelsHidden()
                        .focused($focusedField, equals: .key)
                        .onSubmit(save)
                        .disabled(usesEnvironment || isSaving)

                    if isSaving {
                        ProgressView()
                            .controlSize(.small)
                    } else if status?.source == .keychain, key.isEmpty {
                        Button(action: clear) {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .help(L("清除已保存的密钥", "Remove the saved key"))
                    }
                }
            }

            if let feedback {
                switch feedback {
                case .success(let message):
                    Text(message)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                case .failure(let message):
                    Text(message)
                        .font(.subheadline)
                        .foregroundStyle(.orange)
                }
            }
        } header: {
            Text(L("语音转文字", "Speech to Text"))
        } footer: {
            Text(L(
                "用于长按说话转文字。Base URL 留空使用默认地址；配置与密钥保存在 server 上，不会回传到客户端。",
                "Used for hold-to-talk transcription. Leave Base URL empty to use the default; the configuration and key stay on the server and are never sent back to clients."
            ))
        }
        .task(id: provider) {
            baseURLInput = savedBaseURL(in: state.serverSettings, provider: provider)
            key = ""
            feedback = nil
            status = nil
            await refresh()
        }
        .onChange(of: focusedField) { previous, _ in
            if previous == .baseURL { saveSettings() }
            if previous == .key { save() }
        }
        .onDisappear {
            saveSettings()
            save()
        }
    }

    private func refresh() async {
        let name = secretName
        if case .secretStatus(let latest)? = try? await state.session.request(.secretStatus(name: name)), name == secretName {
            status = latest
        }
    }

    private func saveSettings() {
        let current = state.serverSettings
        guard trimmedBaseURL != savedBaseURL(in: current, provider: provider) else { return }
        var updated = current
        switch provider {
        case .deepseek: updated.speechToTextDeepSeekBaseURL = trimmedBaseURL
        case .magpie: updated.speechToTextMagpieBaseURL = trimmedBaseURL
        }
        state.updateServerSettings(updated)
    }

    private func save() {
        guard !trimmedKey.isEmpty, !usesEnvironment else { return }
        let value = trimmedKey
        let name = secretName
        Task { await update(value, name: name) }
    }

    private func clear() {
        let name = secretName
        Task { await update(nil, name: name) }
    }

    private func update(_ value: String?, name: String) async {
        guard !isSaving else { return }
        isSaving = true
        feedback = nil
        defer { isSaving = false }
        do {
            guard case .secretStatus(let latest) = try await state.session.request(.setSecret(name: name, value: value)) else {
                feedback = .failure(L("server 应答格式不对", "Unexpected server reply"))
                return
            }
            if name == secretName {
                status = latest
            }
            key = ""
            feedback = .success(value == nil ? L("已清除密钥", "Key removed") : L("已保存", "Saved"))
        } catch {
            feedback = .failure(error.localizedDescription)
        }
    }
}
