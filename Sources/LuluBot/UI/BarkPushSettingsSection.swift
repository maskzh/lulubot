import LuluBotCore
import LuluBotDesign
import LuluBotKit
import SwiftUI

/// 服务设置里的 Bark 推送配置区块：总开关走服务端设置，推送地址与加密密钥由 server 写入钥匙串，界面只显示状态不回显明文
struct BarkPushSettingsSection: View {
    @Bindable var state: AppState
    @State private var urlInput = ""
    @State private var encryptionKeyInput = ""
    @State private var urlStatus: SecretStatus?
    @State private var keyStatus: SecretStatus?
    @State private var savingField: Field?
    @State private var isTesting = false
    @State private var feedback: Feedback?
    @FocusState private var focusedField: Field?

    private enum Field {
        case url
        case encryptionKey
    }

    private enum Feedback: Equatable {
        case success(String)
        case failure(String)
    }

    private var trimmedURL: String {
        urlInput.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var trimmedEncryptionKey: String {
        encryptionKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var urlUsesEnvironment: Bool { urlStatus?.source == .environment }
    private var keyUsesEnvironment: Bool { keyStatus?.source == .environment }

    private var urlPrompt: String {
        guard let urlStatus else { return L("读取中…", "Loading…") }
        if urlUsesEnvironment { return L("使用环境变量 BARK_PUSH_URL", "Using BARK_PUSH_URL environment variable") }
        return urlStatus.isConfigured
            ? L("已保存 · 输入新值覆盖", "Saved · type a new URL to replace")
            : L("未配置 · 输入推送地址", "Not set · enter push URL")
    }

    private var keyPrompt: String {
        guard let keyStatus else { return L("读取中…", "Loading…") }
        if keyUsesEnvironment { return L("使用环境变量 BARK_ENCRYPTION_KEY", "Using BARK_ENCRYPTION_KEY environment variable") }
        return keyStatus.isConfigured
            ? L("已保存 · 输入新值覆盖", "Saved · type a new key to replace")
            : L("留空不加密（16 / 24 / 32 位）", "Optional (16 / 24 / 32 chars)")
    }

    var body: some View {
        Section {
            Toggle(L("Bark 推送", "Bark Push"), isOn: Binding(
                get: { state.serverSettings.barkPushEnabled },
                set: { enabled in
                    var updated = state.serverSettings
                    updated.barkPushEnabled = enabled
                    state.updateServerSettings(updated)
                }
            ))

            LabeledContent(L("推送地址", "Push URL")) {
                HStack(spacing: DS.Spacing.sm) {
                    SecureField(L("推送地址", "Push URL"), text: $urlInput, prompt: Text(urlPrompt))
                        .labelsHidden()
                        .focused($focusedField, equals: .url)
                        .onSubmit(saveURL)
                        .disabled(urlUsesEnvironment || savingField == .url)

                    if savingField == .url {
                        ProgressView()
                            .controlSize(.small)
                    } else if urlStatus?.source == .keychain, trimmedURL.isEmpty {
                        Button(action: clearURL) {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .help(L("清除已保存的推送地址", "Remove the saved push URL"))
                    }
                }
            }

            LabeledContent(L("加密密钥", "Encryption Key")) {
                HStack(spacing: DS.Spacing.sm) {
                    SecureField(L("加密密钥", "Encryption Key"), text: $encryptionKeyInput, prompt: Text(keyPrompt))
                        .labelsHidden()
                        .focused($focusedField, equals: .encryptionKey)
                        .onSubmit(saveEncryptionKey)
                        .disabled(keyUsesEnvironment || savingField == .encryptionKey)

                    if savingField == .encryptionKey {
                        ProgressView()
                            .controlSize(.small)
                    } else if keyStatus?.source == .keychain, trimmedEncryptionKey.isEmpty {
                        Button(action: clearEncryptionKey) {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .help(L("清除已保存的加密密钥", "Remove the saved encryption key"))
                    }
                }
            }

            HStack(spacing: DS.Spacing.sm) {
                Button(L("测试推送", "Send Test")) {
                    Task { await sendTestPush() }
                }
                .disabled(isTesting || (trimmedURL.isEmpty && urlStatus?.isConfigured != true))

                if isTesting {
                    ProgressView()
                        .controlSize(.small)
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
            Text(L("iOS 推送（Bark）", "iOS Push (Bark)"))
        } footer: {
            Text(L(
                "未在电脑前查看该会话且手机不在前台时，通过 Bark 推送到 iPhone；推送地址与 16 / 24 / 32 位 AES-CBC 加密密钥保存在 server 上，不会回传到客户端。",
                "Pushes to your iPhone via Bark when you are not viewing the chat on Mac and iOS is not in the foreground. Push URL and 16 / 24 / 32-char AES-CBC encryption key stay on the server and are never sent back to clients."
            ))
        }
        .task { await refreshSecrets() }
        .onChange(of: focusedField) { previous, _ in
            if previous == .url { saveURL() }
            if previous == .encryptionKey { saveEncryptionKey() }
        }
        .onDisappear {
            saveURL()
            saveEncryptionKey()
        }
    }

    private func refreshSecrets() async {
        if case .secretStatus(let latest)? = try? await state.session.request(.secretStatus(name: SecretName.barkPushURL)) {
            urlStatus = latest
        }
        if case .secretStatus(let latest)? = try? await state.session.request(.secretStatus(name: SecretName.barkEncryptionKey)) {
            keyStatus = latest
        }
    }

    private func saveURL() {
        guard !urlUsesEnvironment, !trimmedURL.isEmpty else { return }
        let value = trimmedURL
        Task { await persist(name: SecretName.barkPushURL, value: value, field: .url) }
    }

    private func saveEncryptionKey() {
        guard !keyUsesEnvironment, !trimmedEncryptionKey.isEmpty else { return }
        let value = trimmedEncryptionKey
        Task { await persist(name: SecretName.barkEncryptionKey, value: value, field: .encryptionKey) }
    }

    private func clearURL() {
        Task { await persist(name: SecretName.barkPushURL, value: nil, field: .url) }
    }

    private func clearEncryptionKey() {
        Task { await persist(name: SecretName.barkEncryptionKey, value: nil, field: .encryptionKey) }
    }

    private func persist(name: String, value: String?, field: Field) async {
        guard savingField == nil else { return }
        savingField = field
        feedback = nil
        defer { savingField = nil }
        do {
            guard case .secretStatus(let latest) = try await state.session.request(.setSecret(name: name, value: value)) else {
                feedback = .failure(L("server 应答格式不对", "Unexpected server reply"))
                return
            }
            switch field {
            case .url:
                urlStatus = latest
                urlInput = ""
                feedback = .success(value == nil ? L("已清除推送地址", "Push URL removed") : L("推送地址已保存", "Push URL saved"))
            case .encryptionKey:
                keyStatus = latest
                encryptionKeyInput = ""
                feedback = .success(value == nil ? L("已清除加密密钥", "Encryption key removed") : L("加密密钥已保存", "Encryption key saved"))
            }
        } catch {
            feedback = .failure(error.localizedDescription)
        }
    }

    private func sendTestPush() async {
        guard !isTesting else { return }
        if !urlUsesEnvironment, !trimmedURL.isEmpty {
            await persist(name: SecretName.barkPushURL, value: trimmedURL, field: .url)
        }
        if !keyUsesEnvironment, !trimmedEncryptionKey.isEmpty {
            await persist(name: SecretName.barkEncryptionKey, value: trimmedEncryptionKey, field: .encryptionKey)
        }
        isTesting = true
        feedback = nil
        defer { isTesting = false }
        do {
            let overrideURL = trimmedURL.isEmpty ? nil : trimmedURL
            let overrideKey = trimmedEncryptionKey.isEmpty ? nil : trimmedEncryptionKey
            _ = try await state.session.request(.testBarkPush(url: overrideURL, encryptionKey: overrideKey))
            feedback = .success(L("测试推送已发送", "Test push sent"))
        } catch {
            feedback = .failure(error.localizedDescription)
        }
    }
}
