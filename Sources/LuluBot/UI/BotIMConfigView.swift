import LuluBotCore
import LuluBotIM
import SwiftUI

/// Bot 详情弹框中的 IM 渠道行：默认轻量只读态，点击编辑图标后就地展开配置态
struct BotIMSectionView: View {
    let bot: Bot
    @Bindable var state: AppState

    @State private var isEditing = false
    @State private var enabled = true
    @State private var domain: FeishuDomain = .feishu
    @State private var appId = ""
    @State private var appSecret = ""
    @State private var showSecret = false
    @State private var chatScope: IMChatScope = .directAndGroupMention
    @State private var showInDesktopTranscript = true
    @State private var receiveImages = true

    @State private var isTesting = false
    @State private var testFeedback: TestFeedback?

    private struct TestFeedback: Equatable {
        let isSuccess: Bool
        let message: String
    }

    private var savedChannel: IMChannelConfig? {
        bot.imChannel(kind: .feishu)
    }

    private var connectionState: IMConnectionState {
        guard let channel = savedChannel else { return .disconnected }
        return state.imConnectionState(for: bot.id, channelId: channel.id)
    }

    var body: some View {
        let _ = state.featureSettings.language
        VStack(alignment: .leading, spacing: DS.Spacing.md) {
            if isEditing {
                editorContent
            } else {
                readOnlyRow
            }
        }
        .onChange(of: bot.id) { _, _ in
            isEditing = false
            testFeedback = nil
        }
    }

    // MARK: - 默认只读态

    private var readOnlyRow: some View {
        HStack(spacing: DS.Spacing.md) {
            Text(IMChannelKind.feishu.displayName)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(width: 48, alignment: .leading)

            HStack(spacing: DS.Spacing.sm) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 7, height: 7)
                Text(statusSummary)
                    .font(.subheadline)
                    .foregroundStyle(savedChannel == nil ? .tertiary : .primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .help(statusTooltip)

            Spacer(minLength: DS.Spacing.xs)

            Button {
                loadFromSaved()
                isEditing = true
            } label: {
                Image(systemName: "pencil")
                    .font(.subheadline)
            }
            .buttonStyle(.borderless)
            .hoverTextButton()
            .accessibilityLabel(L("配置飞书", "Configure Feishu"))
            .help(L("配置飞书", "Configure Feishu"))
        }
    }

    private var statusColor: Color {
        guard let channel = savedChannel, channel.feishu?.isConfigured == true else {
            return .secondary.opacity(0.4)
        }
        guard channel.enabled else { return .secondary.opacity(0.6) }
        switch connectionState {
        case .connected: return .green
        case .connecting: return .orange
        case .failed: return .red
        case .disconnected: return .secondary.opacity(0.6)
        }
    }

    private var statusSummary: String {
        guard let channel = savedChannel, channel.feishu?.isConfigured == true else {
            return L("未配置", "Not configured")
        }
        guard channel.enabled else {
            return L("已停用", "Disabled")
        }
        if case .connected(let name) = connectionState, let name, !name.isEmpty {
            return L("已连接 · \(name)", "Connected · \(name)")
        }
        return connectionState.localizedTitle
    }

    private var statusTooltip: String {
        if let err = connectionState.errorMessage {
            return err
        }
        return statusSummary
    }

    // MARK: - 配置态

    private var editorContent: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.lg) {
            HStack(spacing: DS.Spacing.md) {
                Text(L("飞书接入", "Feishu"))
                    .font(.subheadline.weight(.medium))
                Spacer(minLength: DS.Spacing.xs)
                Toggle(L("启用", "Enable"), isOn: $enabled)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .labelsHidden()
                    .help(L("启用或停用飞书连接", "Enable or disable Feishu connection"))
            }

            VStack(alignment: .leading, spacing: DS.Spacing.md) {
                HStack(spacing: DS.Spacing.md) {
                    Text(L("区域", "Region"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: DS.Spacing.xs)
                    Picker("", selection: $domain) {
                        ForEach(FeishuDomain.allCases) { item in
                            Text(item.displayName).tag(item)
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .fixedSize()
                }

                VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                    Text("App ID")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("cli_xxxxxxxxxxxxxxxx", text: $appId)
                        .textFieldStyle(.roundedBorder)
                        .font(.callout)
                }

                VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                    Text("App Secret")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    HStack(spacing: DS.Spacing.sm) {
                        Group {
                            if showSecret {
                                TextField("App Secret", text: $appSecret)
                            } else {
                                SecureField("App Secret", text: $appSecret)
                            }
                        }
                        .textFieldStyle(.roundedBorder)
                        .font(.callout)

                        Button {
                            showSecret.toggle()
                        } label: {
                            Image(systemName: showSecret ? "eye.slash" : "eye")
                                .font(.caption)
                        }
                        .buttonStyle(.borderless)
                        .hoverTextButton()
                        .help(showSecret ? L("隐藏 Secret", "Hide Secret") : L("显示 Secret", "Show Secret"))
                    }
                }
            }

            VStack(alignment: .leading, spacing: DS.Spacing.sm) {
                HStack(spacing: DS.Spacing.md) {
                    Text(L("触发范围", "Trigger"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: DS.Spacing.xs)
                    Picker("", selection: $chatScope) {
                        ForEach(IMChatScope.allCases) { scope in
                            Text(scope.displayName).tag(scope)
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .fixedSize()
                }

                Toggle(L("同步展示在桌面对话流", "Show in desktop chat"), isOn: $showInDesktopTranscript)
                    .toggleStyle(.checkbox)
                    .font(.caption)

                Toggle(L("接收图片附件", "Receive image attachments"), isOn: $receiveImages)
                    .toggleStyle(.checkbox)
                    .font(.caption)
            }

            if let feedback = testFeedback {
                Text(feedback.message)
                    .font(.caption)
                    .foregroundStyle(feedback.isSuccess ? .green : .red)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let err = connectionState.errorMessage, savedChannel?.enabled == true {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: DS.Spacing.sm) {
                Button(isTesting ? L("测试中…", "Testing…") : L("测试连接", "Test")) {
                    runTestConnection()
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
                .disabled(isTesting || !draftFeishuConfig.isConfigured)

                if savedChannel != nil {
                    Button(L("移除", "Remove"), role: .destructive) {
                        state.removeIMChannel(id: IMChannelKind.feishu.rawValue, for: bot)
                        testFeedback = nil
                        isEditing = false
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                }

                Spacer(minLength: 0)

                Button(L("取消", "Cancel")) {
                    testFeedback = nil
                    isEditing = false
                }
                .controlSize(.small)
                .buttonStyle(.bordered)

                Button(L("保存", "Save")) {
                    saveConfig()
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .tint(BrandTheme.accent)
                .disabled(!draftFeishuConfig.isConfigured)
            }

            Text(L(
                "在飞书开放平台开启「机器人」能力，事件订阅选「使用长连接接收事件」并订阅 im.message.receive_v1。",
                "Enable Bot capability in Feishu Open Platform, choose Long Connection for events, and subscribe to im.message.receive_v1."
            ))
            .font(.caption2)
            .foregroundStyle(.tertiary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(DS.Spacing.lg)
        .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
    }

    private var draftFeishuConfig: FeishuChannelConfig {
        FeishuChannelConfig(
            appId: appId.trimmingCharacters(in: .whitespacesAndNewlines),
            appSecret: appSecret.trimmingCharacters(in: .whitespacesAndNewlines),
            domain: domain
        )
    }

    private var draftChannelConfig: IMChannelConfig {
        IMChannelConfig(
            id: savedChannel?.id ?? IMChannelKind.feishu.rawValue,
            kind: .feishu,
            enabled: enabled,
            policy: IMChannelPolicy(
                chatScope: chatScope,
                showInDesktopTranscript: showInDesktopTranscript,
                receiveImages: receiveImages
            ),
            feishu: draftFeishuConfig
        )
    }

    private func loadFromSaved() {
        let saved = savedChannel
        enabled = saved?.enabled ?? true
        domain = saved?.feishu?.domain ?? .feishu
        appId = saved?.feishu?.appId ?? ""
        appSecret = saved?.feishu?.appSecret ?? ""
        showSecret = false
        chatScope = saved?.policy.chatScope ?? .directAndGroupMention
        showInDesktopTranscript = saved?.policy.showInDesktopTranscript ?? true
        receiveImages = saved?.policy.receiveImages ?? true
        testFeedback = nil
    }

    private func runTestConnection() {
        let config = draftChannelConfig
        isTesting = true
        testFeedback = nil
        Task {
            do {
                let result = try await state.testIMConnection(config)
                testFeedback = TestFeedback(isSuccess: true, message: result.detail)
            } catch {
                testFeedback = TestFeedback(isSuccess: false, message: error.localizedDescription)
            }
            isTesting = false
        }
    }

    private func saveConfig() {
        state.updateIMChannel(draftChannelConfig, for: bot)
        testFeedback = nil
        isEditing = false
    }
}
