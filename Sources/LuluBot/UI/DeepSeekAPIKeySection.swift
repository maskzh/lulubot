import LuluBotCore
import LuluBotKit
import SwiftUI

/// 设置里的 DeepSeek API Key：密钥由 server 写入钥匙串，界面只显示状态，永不回传明文
struct DeepSeekAPIKeySection: View {
    @Bindable var state: AppState
    @State private var key = ""
    @State private var status: SecretStatus?
    @State private var errorMessage: String?
    @State private var isSaving = false

    private var trimmedKey: String { key.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var statusText: String {
        guard let status else { return L("读取中…", "Loading…") }
        return status.isConfigured ? L("已配置", "Configured") : L("未配置", "Not Configured")
    }

    var body: some View {
        Section {
            LabeledContent(L("状态", "Status")) {
                Text(statusText)
                    .foregroundStyle(status?.isConfigured == true ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
            }
            SecureField(L("API Key", "API Key"), text: $key)
                .onSubmit(save)
            HStack {
                Button(L("保存", "Save"), action: save)
                    .disabled(trimmedKey.isEmpty || isSaving)
                Button(L("清除", "Clear"), action: clear)
                    .disabled(isSaving)
                if isSaving {
                    ProgressView()
                        .controlSize(.small)
                }
            }
            if let errorMessage {
                Text(errorMessage)
                    .foregroundStyle(.orange)
            }
            if status?.source == .environment {
                Text(L("当前使用环境变量 DEEPSEEK_API_KEY", "Using the DEEPSEEK_API_KEY environment variable"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("DeepSeek API Key")
        } footer: {
            Text(L("用于语音识别等功能。密钥保存在 server 上，不会回传到客户端。",
                   "Used for speech recognition and more. The key stays on the server and is never sent back to clients."))
        }
        .task { await refresh() }
    }

    private func refresh() async {
        if case .secretStatus(let latest)? = try? await state.session.request(.secretStatus(name: SecretName.deepseekAPIKey)) {
            status = latest
        }
    }

    private func save() {
        guard !trimmedKey.isEmpty else { return }
        Task { await update(trimmedKey) }
    }

    private func clear() {
        Task { await update(nil) }
    }

    private func update(_ value: String?) async {
        guard !isSaving else { return }
        isSaving = true
        defer { isSaving = false }
        do {
            guard case .secretStatus(let latest) = try await state.session.request(.setSecret(name: SecretName.deepseekAPIKey, value: value)) else {
                errorMessage = L("server 应答格式不对", "Unexpected server reply")
                return
            }
            status = latest
            key = ""
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
