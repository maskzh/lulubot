import LuluBotCore
import LuluBotDesign
import LuluBotKit
import SwiftUI

/// 通用设置里的 Bark 推送配置区块：开关、推送地址与测试推送按钮
struct BarkPushSettingsSection: View {
    /// 推送地址占位示例
    private static let urlPlaceholder = "https://api.day.app/<key>"

    @Bindable var state: AppState
    @State private var urlText = ""
    @State private var isTesting = false
    @State private var testFeedback: TestFeedback?
    @FocusState private var isURLFocused: Bool

    private enum TestFeedback: Equatable {
        case success(String)
        case failure(String)
    }

    private var trimmedURL: String {
        urlText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        Section {
            Toggle(L("Bark 推送", "Bark Push"), isOn: Binding(
                get: { state.featureSettings.barkPushEnabled },
                set: { enabled in
                    var updated = state.featureSettings
                    updated.barkPushEnabled = enabled
                    updated.barkPushURL = trimmedURL
                    state.updateFeatureSettings(updated)
                }
            ))

            TextField(
                L("推送地址", "Push URL"),
                text: $urlText,
                prompt: Text(Self.urlPlaceholder)
            )
            .focused($isURLFocused)
            .onSubmit(commitURL)

            HStack(spacing: DS.Spacing.sm) {
                Button(L("测试推送", "Send Test")) {
                    commitURL()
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
                "未在电脑前查看该会话且手机不在前台时，通过 Bark 推送到 iPhone。",
                "Pushes to your iPhone via Bark when you are not viewing the chat on Mac and iOS is not in the foreground."
            ))
        }
        .onAppear {
            urlText = state.featureSettings.barkPushURL
        }
        .onChange(of: state.featureSettings.barkPushURL) { _, next in
            if !isURLFocused, urlText != next {
                urlText = next
            }
        }
        .onChange(of: isURLFocused) { _, focused in
            if !focused { commitURL() }
        }
        .onDisappear(perform: commitURL)
    }

    private func commitURL() {
        let cleaned = trimmedURL
        if urlText != cleaned {
            urlText = cleaned
        }
        guard cleaned != state.featureSettings.barkPushURL else { return }
        var updated = state.featureSettings
        updated.barkPushURL = cleaned
        state.updateFeatureSettings(updated)
    }

    private func sendTestPush() async {
        guard !isTesting else { return }
        isTesting = true
        testFeedback = nil
        defer { isTesting = false }
        do {
            _ = try await state.session.request(.testBarkPush(url: trimmedURL))
            testFeedback = .success(L("测试推送已发送", "Test push sent"))
        } catch {
            testFeedback = .failure(error.localizedDescription)
        }
    }
}
