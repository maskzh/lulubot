import LuluBotCore
import LuluBotDesign
import LuluBotKit
import SwiftUI

/// 服务设置里的 Bark 推送配置区块：开关、推送地址、可选加密密钥与测试推送按钮
struct BarkPushSettingsSection: View {
    /// 推送地址占位示例
    private static let urlPlaceholder = "https://api.day.app/<key>"

    @Bindable var state: AppState
    @State private var urlText = ""
    @State private var encryptionKeyText = ""
    @State private var isTesting = false
    @State private var testFeedback: TestFeedback?
    @FocusState private var focusedField: Field?

    private enum Field {
        case url
        case encryptionKey
    }

    private enum TestFeedback: Equatable {
        case success(String)
        case failure(String)
    }

    private var trimmedURL: String {
        urlText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var trimmedEncryptionKey: String {
        encryptionKeyText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        Section {
            Toggle(L("Bark 推送", "Bark Push"), isOn: Binding(
                get: { state.featureSettings.barkPushEnabled },
                set: { enabled in
                    var updated = state.featureSettings
                    updated.barkPushEnabled = enabled
                    updated.barkPushURL = trimmedURL
                    updated.barkPushEncryptionKey = trimmedEncryptionKey
                    state.updateFeatureSettings(updated)
                }
            ))

            TextField(
                L("推送地址", "Push URL"),
                text: $urlText,
                prompt: Text(Self.urlPlaceholder)
            )
            .focused($focusedField, equals: .url)
            .onSubmit(commitSettings)

            LabeledContent(L("加密密钥", "Encryption Key")) {
                HStack(spacing: DS.Spacing.sm) {
                    SecureField(
                        L("加密密钥", "Encryption Key"),
                        text: $encryptionKeyText,
                        prompt: Text(L("留空不加密（16 / 24 / 32 位）", "Optional (16 / 24 / 32 chars)"))
                    )
                    .labelsHidden()
                    .focused($focusedField, equals: .encryptionKey)
                    .onSubmit(commitSettings)

                    if !trimmedEncryptionKey.isEmpty {
                        Button(action: clearEncryptionKey) {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .help(L("清除加密密钥", "Clear encryption key"))
                    }
                }
            }

            HStack(spacing: DS.Spacing.sm) {
                Button(L("测试推送", "Send Test")) {
                    commitSettings()
                    Task { await sendTestPush() }
                }
                .disabled(isTesting || trimmedURL.isEmpty)

                if isTesting {
                    ProgressView()
                        .controlSize(.small)
                } else if let testFeedback {
                    switch testFeedback {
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
            }
        } header: {
            Text(L("iOS 推送（Bark）", "iOS Push (Bark)"))
        } footer: {
            Text(L(
                "未在电脑前查看该会话且手机不在前台时，通过 Bark 推送到 iPhone；填写 16 / 24 / 32 位密钥将按 AES-CBC 加密发送。",
                "Pushes to your iPhone via Bark when you are not viewing the chat on Mac and iOS is not in the foreground. Enter a 16 / 24 / 32-char key for AES-CBC encryption."
            ))
        }
        .onAppear {
            urlText = state.featureSettings.barkPushURL
            encryptionKeyText = state.featureSettings.barkPushEncryptionKey
        }
        .onChange(of: state.featureSettings.barkPushURL) { _, next in
            if focusedField != .url, urlText != next {
                urlText = next
            }
        }
        .onChange(of: state.featureSettings.barkPushEncryptionKey) { _, next in
            if focusedField != .encryptionKey, encryptionKeyText != next {
                encryptionKeyText = next
            }
        }
        .onChange(of: focusedField) { _, focused in
            if focused == nil { commitSettings() }
        }
        .onDisappear(perform: commitSettings)
    }

    private func clearEncryptionKey() {
        encryptionKeyText = ""
        testFeedback = nil
        commitSettings()
    }

    private func commitSettings() {
        let cleanedURL = trimmedURL
        let cleanedKey = trimmedEncryptionKey
        if urlText != cleanedURL {
            urlText = cleanedURL
        }
        if encryptionKeyText != cleanedKey {
            encryptionKeyText = cleanedKey
        }
        guard cleanedURL != state.featureSettings.barkPushURL
                || cleanedKey != state.featureSettings.barkPushEncryptionKey else { return }
        var updated = state.featureSettings
        updated.barkPushURL = cleanedURL
        updated.barkPushEncryptionKey = cleanedKey
        state.updateFeatureSettings(updated)
    }

    private func sendTestPush() async {
        guard !isTesting else { return }
        isTesting = true
        testFeedback = nil
        defer { isTesting = false }
        do {
            _ = try await state.session.request(.testBarkPush(url: trimmedURL, encryptionKey: trimmedEncryptionKey))
            testFeedback = .success(L("测试推送已发送", "Test push sent"))
        } catch {
            testFeedback = .failure(error.localizedDescription)
        }
    }
}
