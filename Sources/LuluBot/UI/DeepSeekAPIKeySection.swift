import LuluBotCore
import LuluBotDesign
import LuluBotKit
import SwiftUI

/// 服务设置里的 DeepSeek API Key：密钥由 server 写入钥匙串，界面只显示状态，永不回传明文
struct DeepSeekAPIKeySection: View {
    @Bindable var state: AppState
    @State private var key = ""
    @State private var status: SecretStatus?
    @State private var feedback: SaveFeedback?
    @State private var isSaving = false
    @FocusState private var isKeyFocused: Bool

    private enum SaveFeedback: Equatable {
        case success(String)
        case failure(String)
    }

    private var trimmedKey: String { key.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var usesEnvironment: Bool { status?.source == .environment }

    /// 状态写在占位文字里，省掉单独的状态行
    private var prompt: String {
        guard let status else { return L("读取中…", "Loading…") }
        if usesEnvironment { return L("使用环境变量 DEEPSEEK_API_KEY", "Using DEEPSEEK_API_KEY environment variable") }
        return status.isConfigured
            ? L("已保存 · 输入新值覆盖", "Saved · type a new key to replace")
            : L("未配置 · 输入 API Key", "Not set · enter API Key")
    }

    var body: some View {
        Section {
            LabeledContent("API Key") {
                HStack(spacing: DS.Spacing.sm) {
                    SecureField("API Key", text: $key, prompt: Text(prompt))
                        .labelsHidden()
                        .focused($isKeyFocused)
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
            Text("DeepSeek")
        } footer: {
            Text(L("用于语音识别等功能。密钥保存在 server 上，不会回传到客户端。",
                   "Used for speech recognition and more. The key stays on the server and is never sent back to clients."))
        }
        .task { await refresh() }
        .onChange(of: isKeyFocused) { _, focused in
            if !focused { save() }
        }
        .onDisappear(perform: save)
    }

    private func refresh() async {
        if case .secretStatus(let latest)? = try? await state.session.request(.secretStatus(name: SecretName.deepseekAPIKey)) {
            status = latest
        }
    }

    private func save() {
        guard !trimmedKey.isEmpty, !usesEnvironment else { return }
        Task { await update(trimmedKey) }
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
            guard case .secretStatus(let latest) = try await state.session.request(.setSecret(name: SecretName.deepseekAPIKey, value: value)) else {
                feedback = .failure(L("server 应答格式不对", "Unexpected server reply"))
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
