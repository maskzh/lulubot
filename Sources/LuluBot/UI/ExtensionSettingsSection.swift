import LuluBotCore
import LuluBotDesign
import LuluBotKit
import SwiftUI

/// 集成页的扩展配置单元：启用开关、可选 Base URL 覆盖与 API Key（密钥只由 server 保存，界面只显示状态）
struct ExtensionSettingsSection: View {
    @Bindable var state: AppState
    let title: String
    let enabledKeyPath: WritableKeyPath<ServerSettings, Bool>
    let baseURLKeyPath: WritableKeyPath<ServerSettings, String>
    let baseURLPrompt: String
    let secretName: String
    let keyOptional: Bool
    let footer: String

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

    private var trimmedBaseURL: String { baseURLInput.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedKey: String { key.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var usesEnvironment: Bool { status?.source == .environment }

    /// 状态写在占位文字里，省掉单独的状态行
    private var keyPrompt: String {
        guard let status else { return L("读取中…", "Loading…") }
        if usesEnvironment { return L("使用环境变量 \(secretName)", "Using \(secretName) environment variable") }
        if status.isConfigured { return L("已保存 · 输入新值覆盖", "Saved · type a new key to replace") }
        return keyOptional ? L("选填 · 输入 API Key", "Optional · enter API Key") : L("未配置 · 输入 API Key", "Not set · enter API Key")
    }

    var body: some View {
        Section {
            Toggle(L("启用 \(title)", "Enable \(title)"), isOn: Binding(
                get: { state.serverSettings[keyPath: enabledKeyPath] },
                set: { enabled in
                    var updated = state.serverSettings
                    updated[keyPath: enabledKeyPath] = enabled
                    state.updateServerSettings(updated)
                }
            ))

            TextField(L("Base URL", "Base URL"), text: $baseURLInput, prompt: Text(baseURLPrompt))
                .focused($focusedField, equals: .baseURL)
                .onSubmit(saveBaseURL)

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
                        .foregroundStyle(DS.StatusColor.warning)
                }
            }
        } header: {
            Text(title)
        } footer: {
            Text(footer)
        }
        .task(id: secretName) {
            baseURLInput = state.serverSettings[keyPath: baseURLKeyPath]
            key = ""
            feedback = nil
            status = nil
            await refresh()
        }
        .onChange(of: focusedField) { previous, _ in
            if previous == .baseURL { saveBaseURL() }
            if previous == .key { save() }
        }
        .onDisappear {
            saveBaseURL()
            save()
        }
    }

    private func refresh() async {
        if case .secretStatus(let latest)? = try? await state.session.request(.secretStatus(name: secretName)) {
            status = latest
        }
    }

    private func saveBaseURL() {
        guard trimmedBaseURL != state.serverSettings[keyPath: baseURLKeyPath] else { return }
        var updated = state.serverSettings
        updated[keyPath: baseURLKeyPath] = trimmedBaseURL
        state.updateServerSettings(updated)
    }

    private func save() {
        guard !trimmedKey.isEmpty, !usesEnvironment else { return }
        let value = trimmedKey
        Task { await update(value) }
    }

    private func clear() {
        Task { await update(nil) }
    }

    private func update(_ value: String?) async {
        guard !isSaving else { return }
        isSaving = true
        feedback = nil
        defer { isSaving = false }
        do {
            guard case .secretStatus(let latest) = try await state.session.request(.setSecret(name: secretName, value: value)) else {
                feedback = .failure(L("服务端响应异常", "Unexpected server response"))
                return
            }
            status = latest
            key = ""
            feedback = .success(value == nil ? L("已清除密钥", "Key removed") : L("已保存", "Saved"))
        } catch {
            feedback = .failure(error.localizedDescription)
        }
    }
}
