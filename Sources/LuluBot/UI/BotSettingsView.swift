import AppKit
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 精简 Bot 信息向下弹出框：点击顶部当前 Bot 胶囊展开，编辑名称/简介与查看基础信息，操作收纳到「更多」菜单
struct BotInfoPopover: View {
    let botId: String
    @Bindable var state: AppState

    @State private var nameInput = ""
    @State private var summaryInput = ""
    /// 待确认切换的目标 Agent（Bot 已有会话时弹出二次确认，防误触丢失当前会话）
    @State private var pendingSwitchAgent: ExternalAgent?
    /// 正在编辑的资料字段；默认只读，点编辑图标后才出现输入框
    @State private var editingField: ProfileField?
    @FocusState private var focusedField: ProfileField?

    private enum ProfileField { case name, summary, agent, hotKey }

    private static let avatarSize: CGFloat = 46

    private var bot: Bot? {
        state.bots.first { $0.id == botId }
    }

    var body: some View {
        let _ = state.featureSettings.language
        return Group {
            if let bot {
                content(for: bot)
            } else {
                Text(L("Bot 不存在", "Bot not found"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(16)
            }
        }
        .frame(width: 308)
        .task(id: botId) {
            syncFields()
            await state.refreshBotStates()
        }
        .onDisappear { saveProfile() }
        .confirmationDialog(
            L("切换为 \(pendingSwitchAgent?.name ?? "")？", "Switch to \(pendingSwitchAgent?.name ?? "")?"),
            isPresented: Binding(
                get: { pendingSwitchAgent != nil },
                set: { if !$0 { pendingSwitchAgent = nil } }
            ),
            presenting: pendingSwitchAgent
        ) { targetAgent in
            Button(L("切换并开启新话题", "Switch & Start New Topic")) {
                if let bot {
                    state.switchBotAgent(bot, to: targetAgent)
                }
                pendingSwitchAgent = nil
            }
        } message: { _ in
            Text(L("将结束当前会话并开启新话题，聊天记录、长期记忆与工作目录均会保留。", "This ends the current session and starts a new topic. Chat history, long-term memory, and workspace files are preserved."))
        }
    }

    private func content(for bot: Bot) -> some View {
        let runtimeStatus = state.status(of: bot)
        let runtime = runtimeStatus.state
        let agentName = state.agent(for: bot)?.name ?? bot.agentId
        let turnCount = runtimeStatus.turn ?? 0

        return VStack(alignment: .leading, spacing: 14) {
            // 顶部身份区：头像 + 名称 + Agent/状态/Lead 标记
            HStack(spacing: DS.Spacing.xl) {
                BotAvatar(bot: bot, size: Self.avatarSize)
                    .overlay(alignment: .bottomTrailing) {
                        BotStatusBadge(state: runtime, avatarSize: Self.avatarSize, isLead: bot.isLead)
                    }
                VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                    HStack(spacing: DS.Spacing.sm) {
                        Text(bot.name)
                            .font(.headline)
                            .lineLimit(1)
                        if bot.isLead {
                            Text("Lead")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(BrandTheme.accent)
                                .padding(.horizontal, DS.Spacing.sm)
                                .padding(.vertical, 1)
                                .background(BrandTheme.subtleTintFill, in: Capsule())
                        }
                    }
                    HStack(spacing: 4) {
                        Text("\(agentName) · \(runtime.title)")
                        if turnCount > 0 {
                            Text(L("· \(turnCount) 轮", "· \(turnCount) turns"))
                        }
                    }
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    if let sessionTitle = state.sessionTitles[bot.id] {
                        Text(sessionTitle)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }

            Divider()

            // 精简可编辑资料（默认全部只读态，点编辑图标后再进入编辑）
            VStack(alignment: .leading, spacing: DS.Spacing.xl) {
                profileRow(.name, label: L("名称", "Name"), placeholder: L("Bot 名称", "Bot Name"), text: $nameInput)
                profileRow(.summary, label: L("简介", "Summary"), placeholder: L("添加简介", "Add a summary"), text: $summaryInput)
                agentSwitchRow(for: bot)
                hotKeyRow(for: bot)
            }

            Divider()

            // 精简基础元信息与会话上下文重置
            VStack(alignment: .leading, spacing: DS.Spacing.md) {
                HStack(spacing: DS.Spacing.md) {
                    Text(L("会话", "Session"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(width: 48, alignment: .leading)
                    Text(bot.herdrSessionName)
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    Spacer(minLength: DS.Spacing.xs)
                    Button(L("开启新话题", "New Topic")) {
                        state.resetBotContext(bot)
                    }
                    .controlSize(.mini)
                    .buttonStyle(.bordered)
                    .help(L("开启一段全新话题，保留上方聊天记录与长期记忆 (⌥⌘N)", "Start a fresh topic while keeping chat history and long-term memory (⌥⌘N)"))
                }
                infoRow(L("记忆", "Memory"), value: bot.memoryNamespace)
                HStack(spacing: DS.Spacing.md) {
                    Text(L("目录", "Folder"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(width: 48, alignment: .leading)
                    Text(abbreviatedPath(bot.workspacePath))
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .help(bot.workspacePath)
                    Spacer(minLength: DS.Spacing.xs)
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: bot.workspacePath)])
                    } label: {
                        Image(systemName: "folder")
                            .font(.subheadline)
                            .frame(width: DS.Control.smallIconButtonSize, height: DS.Control.smallIconButtonSize)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .hoverIconButton()
                    .accessibilityLabel(L("在访达中显示", "Reveal in Finder"))
                    .help(L("在访达中显示", "Reveal in Finder"))
                    // 远程工作区不在本机
                    .disabled(state.isRemote)
                }
            }

            Divider()

            // IM 渠道（默认只读一行，按需展开配置）
            BotIMSectionView(bot: bot, state: state)

            BotScheduleSectionView(bot: bot, state: state)

            let activeSubagents = state.subagents(for: bot)
            if !activeSubagents.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: DS.Spacing.md) {
                    Text(L("运行中的子 Agent（\(activeSubagents.count)）", "Active Subagents (\(activeSubagents.count))"))
                        .font(DS.Typography.sectionHeader)
                        .foregroundStyle(.secondary)
                    ForEach(activeSubagents) { sub in
                        HStack(spacing: DS.Spacing.md) {
                            Circle()
                                .fill(sub.status.state.color)
                                .frame(width: 7, height: 7)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(sub.name)
                                    .font(.subheadline.weight(.medium))
                                    .lineLimit(1)
                                Text("\(sub.agentId) · \(URL(fileURLWithPath: sub.cwd).lastPathComponent)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: DS.Spacing.xs)
                            HStack(spacing: BotPopoverRowActionButton.spacing) {
                                BotPopoverRowActionButton(
                                    systemName: "terminal",
                                    accessibilityLabel: L("在终端中查看", "Open in Terminal"),
                                    help: L("在终端中查看", "Open in Terminal")
                                ) {
                                    state.openSubagentInTerminal(sub)
                                }
                                if state.isRexInstalled {
                                    BotPopoverRowActionButton(
                                        systemName: "apple.terminal.on.rectangle",
                                        accessibilityLabel: L("在 Rex 中查看", "Open in Rex"),
                                        help: L("在 Rex 中查看", "Open in Rex")
                                    ) {
                                        state.openSubagentInRex(sub)
                                    }
                                }
                                BotPopoverRowActionButton(
                                    systemName: "stop.circle",
                                    accessibilityLabel: L("停止子 Agent", "Stop Subagent"),
                                    help: L("停止子 Agent", "Stop Subagent")
                                ) {
                                    state.stopSubagent(sub)
                                }
                            }
                        }
                    }
                }
            }

            let visibleSharedSkills = state.sharedSkills.filter { !MentionParser.hiddenInternalSkills.contains($0) }
            if !visibleSharedSkills.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: DS.Spacing.md) {
                    Text(L("共享技能", "Shared Skills"))
                        .font(DS.Typography.sectionHeader)
                        .foregroundStyle(.secondary)
                    ForEach(visibleSharedSkills, id: \.self) { skill in
                        Toggle(skill, isOn: skillBinding(skill, for: bot))
                            .toggleStyle(.checkbox)
                            .font(.callout)
                    }
                }
            }
        }
        .padding(18)
        // 点弹框里其他地方（不可聚焦区域不会让输入框失焦）也结束编辑
        .contentShape(Rectangle())
        .onTapGesture {
            if let editing = editingField { finishEditing(editing) }
        }
    }

    /// Agent 切换行：默认只读展示当前 Agent，进入编辑态后再筛选已安装 Agent 并渲染选择器
    private func agentSwitchRow(for bot: Bot) -> some View {
        let currentName = state.agent(for: bot)?.name ?? bot.agentId
        return HStack(spacing: DS.Spacing.md) {
            Text("Agent")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Spacer(minLength: DS.Spacing.xs)
            if editingField == .agent {
                let choices = state.agents.filter { state.isAgentInstalled($0) || $0.id == bot.agentId }
                Picker("", selection: Binding(
                    get: { bot.agentId },
                    set: { nextId in
                        guard nextId != bot.agentId,
                              let target = choices.first(where: { $0.id == nextId }) else { return }
                        editingField = nil
                        let hasActiveOrHistory = bot.hasConversation || state.status(of: bot).state != .offline
                        if hasActiveOrHistory {
                            pendingSwitchAgent = target
                        } else {
                            state.switchBotAgent(bot, to: target)
                        }
                    }
                )) {
                    ForEach(choices) { agent in
                        Text(agent.name).tag(agent.id)
                    }
                }
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()

                Button {
                    editingField = nil
                } label: {
                    Image(systemName: "checkmark")
                        .font(.subheadline)
                        .frame(width: DS.Control.smallIconButtonSize, height: DS.Control.smallIconButtonSize)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .hoverIconButton()
                .accessibilityLabel(L("完成", "Done"))
                .help(L("完成", "Done"))
            } else {
                Text(currentName)
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Button {
                    if let editing = editingField { finishEditing(editing) }
                    editingField = .agent
                } label: {
                    Image(systemName: "pencil")
                        .font(.subheadline)
                        .frame(width: DS.Control.smallIconButtonSize, height: DS.Control.smallIconButtonSize)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .hoverIconButton()
                .accessibilityLabel(L("切换 Agent", "Switch Agent"))
                .help(L("切换 Agent", "Switch Agent"))
            }
        }
        .frame(minHeight: DS.Control.editableRowMinHeight)
    }

    /// 全局快捷键行：默认只读展示当前快捷键，进入编辑态后再加载录制控件
    private func hotKeyRow(for bot: Bot) -> some View {
        let isUnavailable = bot.hotKey.map { state.unavailableHotKeys.contains($0) } ?? false
        return HStack(spacing: DS.Spacing.md) {
            Text(L("全局快捷键", "Global Shortcut"))
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Spacer(minLength: DS.Spacing.xs)
            if editingField == .hotKey {
                BotHotKeyRecorder(state: state, bot: bot)
                    .controlSize(.small)
                Button {
                    editingField = nil
                } label: {
                    Image(systemName: "checkmark")
                        .font(.subheadline)
                        .frame(width: DS.Control.smallIconButtonSize, height: DS.Control.smallIconButtonSize)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .hoverIconButton()
                .accessibilityLabel(L("完成", "Done"))
                .help(L("完成", "Done"))
            } else {
                if let display = bot.hotKey?.display {
                    Text(display)
                        .font(DS.Typography.shortcut)
                        .tracking(DS.Typography.shortcutTracking)
                        .foregroundStyle(isUnavailable ? .red : .primary)
                        .help(isUnavailable ? L("已被占用", "In use") : display)
                } else {
                    Text(L("未设置", "Not set"))
                        .font(.subheadline)
                        .foregroundStyle(.tertiary)
                }
                Button {
                    if let editing = editingField { finishEditing(editing) }
                    editingField = .hotKey
                } label: {
                    Image(systemName: "pencil")
                        .font(.subheadline)
                        .frame(width: DS.Control.smallIconButtonSize, height: DS.Control.smallIconButtonSize)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .hoverIconButton()
                .accessibilityLabel(L("编辑全局快捷键", "Edit Global Shortcut"))
                .help(L("编辑全局快捷键", "Edit Global Shortcut"))
            }
        }
        .frame(minHeight: DS.Control.editableRowMinHeight)
    }

    private func profileRow(_ field: ProfileField, label: String, placeholder: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            if editingField == field {
                profileTextField(placeholder: placeholder, text: text)
                    .focused($focusedField, equals: field)
                    .onSubmit { finishEditing(field) }
                    // 弹框里输入框刚出现时还没挂到窗口上，下一轮再聚焦才能生效
                    .onAppear { DispatchQueue.main.async { focusedField = field } }
                    .onChange(of: focusedField) { _, focused in
                        if focused != field { finishEditing(field) }
                    }
            } else {
                // 垫一个隐藏的同款输入框占位，只读态与编辑态高度严格一致，切换不抖动
                ZStack {
                    profileTextField(placeholder: placeholder, text: text).hidden()
                    profileReadOnly(field, label: label, placeholder: placeholder, text: text)
                }
            }
        }
    }

    /// 名称 / 简介只读态：文字 + 编辑按钮
    private func profileReadOnly(_ field: ProfileField, label: String, placeholder: String, text: Binding<String>) -> some View {
        HStack(spacing: DS.Spacing.sm) {
            let value = text.wrappedValue
            Text(value.isEmpty ? placeholder : value)
                .font(.callout)
                .foregroundStyle(value.isEmpty ? .tertiary : .primary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer(minLength: DS.Spacing.xs)
            Button {
                if let editing = editingField { finishEditing(editing) }
                editingField = field
            } label: {
                Image(systemName: "pencil")
                    .font(.subheadline)
                    .frame(width: DS.Control.smallIconButtonSize, height: DS.Control.smallIconButtonSize)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .hoverIconButton()
            .accessibilityLabel(L("编辑\(label)", "Edit \(label)"))
            .help(L("编辑\(label)", "Edit \(label)"))
        }
    }

    /// 名称 / 简介输入框（编辑态使用，只读态隐藏占位）
    private func profileTextField(placeholder: String, text: Binding<String>) -> some View {
        TextField(placeholder, text: text, axis: .vertical)
            .textFieldStyle(.roundedBorder)
            .font(.callout)
            .lineLimit(1...2)
            // 输入框边框向外扩，文字位置与只读态一致
            .padding(.horizontal, -DS.Spacing.sm)
    }

    /// 结束某个字段的编辑：保存并回到只读（只收起自己，不影响刚切换过去的另一个字段）
    private func finishEditing(_ field: ProfileField) {
        if field == .hotKey && state.isRecordingHotKey { return }
        if field == .name || field == .summary { saveProfile() }
        if editingField == field { editingField = nil }
    }

    private func infoRow(_ label: String, value: String) -> some View {
        HStack(spacing: DS.Spacing.md) {
            Text(label)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(width: 48, alignment: .leading)
            Text(value)
                .font(.subheadline)
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
    }

    private func abbreviatedPath(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path.hasPrefix(home) {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }

    private func syncFields() {
        guard let bot else { return }
        nameInput = bot.name
        summaryInput = bot.summary ?? ""
    }

    private func saveProfile() {
        guard let bot else { return }
        let name = nameInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let summary = summaryInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            nameInput = bot.name
            return
        }
        guard name != bot.name || (summary.isEmpty ? nil : summary) != bot.summary else { return }
        var updated = bot
        updated.name = name
        updated.summary = summary.isEmpty ? nil : summary
        state.updateBot(updated)
    }

    private func skillBinding(_ skill: String, for bot: Bot) -> Binding<Bool> {
        Binding(
            get: { bot.enabledSkills.contains(skill) },
            set: { enabled in
                var updated = bot
                if enabled, !updated.enabledSkills.contains(skill) {
                    updated.enabledSkills.append(skill)
                } else if !enabled {
                    updated.enabledSkills.removeAll { $0 == skill }
                }
                state.updateBot(updated)
            }
        )
    }
}
