import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// Bot 详情 Sheet 中的 IM 渠道行：默认轻量只读态，点击编辑图标后就地展开配置态
struct BotIMSectionView: View {
    let bot: Bot
    let connection: MacConnection
    @Bindable var state: AppState

    @State private var isEditing = false
    @State private var enabled = true
    @State private var appId = ""
    @State private var appSecret = ""
    @State private var showSecret = false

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
        return state.imConnectionState(for: bot.id, channelId: channel.id, on: connection)
    }

    var body: some View {
        let _ = state.clientPreferences.language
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
                .frame(width: DS.Layout.formLabelWidth, alignment: .leading)

            HStack(spacing: DS.Spacing.sm) {
                Circle()
                    .fill(statusColor)
                    .frame(width: DS.Control.statusDotSize, height: DS.Control.statusDotSize)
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
                    .frame(width: DS.Control.smallIconButtonSize, height: DS.Control.smallIconButtonSize)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .hoverIconButton()
            .accessibilityLabel(L("配置飞书", "Configure Feishu"))
            .help(L("配置飞书", "Configure Feishu"))
        }
    }

    private var statusColor: Color {
        guard let channel = savedChannel, channel.feishu?.isConfigured == true else {
            return DS.StatusColor.offline
        }
        guard channel.enabled else { return DS.StatusColor.offline }
        switch connectionState {
        case .connected: return DS.StatusColor.success
        case .connecting: return DS.StatusColor.connecting
        case .failed: return DS.StatusColor.error
        case .disconnected: return DS.StatusColor.offline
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

            if let feedback = testFeedback {
                Text(feedback.message)
                    .font(.caption)
                    .foregroundStyle(feedback.isSuccess ? DS.StatusColor.success : DS.StatusColor.error)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let err = connectionState.errorMessage, savedChannel?.enabled == true {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(DS.StatusColor.error)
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
                        state.removeIMChannel(id: IMChannelKind.feishu.rawValue, for: bot, on: connection)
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
                .brandProminentButtonStyle()
                .disabled(!draftFeishuConfig.isConfigured)
            }
        }
        .padding(DS.Spacing.lg)
        .background(DS.Surface.blockFill, in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
    }

    private var draftFeishuConfig: FeishuChannelConfig {
        FeishuChannelConfig(
            appId: appId.trimmingCharacters(in: .whitespacesAndNewlines),
            appSecret: appSecret.trimmingCharacters(in: .whitespacesAndNewlines),
            domain: .feishu
        )
    }

    private var draftChannelConfig: IMChannelConfig {
        IMChannelConfig(
            id: savedChannel?.id ?? IMChannelKind.feishu.rawValue,
            kind: .feishu,
            enabled: enabled,
            policy: IMChannelPolicy(
                chatScope: .directAndGroupMention,
                showInDesktopTranscript: true,
                receiveImages: true
            ),
            feishu: draftFeishuConfig
        )
    }

    private func loadFromSaved() {
        let saved = savedChannel
        enabled = saved?.enabled ?? true
        appId = saved?.feishu?.appId ?? ""
        appSecret = saved?.feishu?.appSecret ?? ""
        showSecret = false
        testFeedback = nil
    }

    private func runTestConnection() {
        let config = draftChannelConfig
        isTesting = true
        testFeedback = nil
        Task {
            do {
                let result = try await state.testIMConnection(config, on: connection)
                testFeedback = TestFeedback(isSuccess: true, message: result.detail)
            } catch {
                testFeedback = TestFeedback(isSuccess: false, message: error.localizedDescription)
            }
            isTesting = false
        }
    }

    private func saveConfig() {
        state.updateIMChannel(draftChannelConfig, for: bot, on: connection)
        testFeedback = nil
        isEditing = false
    }
}
