import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// Bot 详情 Sheet：点击顶部当前会话标题 / Bot 名称打开，编辑名称 / 简介、管理基础信息及 Lead / 删除操作
struct BotInfoSheet: View {
    let botId: String
    let connection: MacConnection
    @Bindable var state: AppState
    /// 父窗口封顶后的 Sheet 内容尺寸
    let size: CGSize
    let onClose: () -> Void
    /// 删除 Bot 后的回调（如关闭对应独立窗口）
    let onDeleted: (() -> Void)?

    @State private var nameInput = ""
    @State private var summaryInput = ""
    @State private var modelInput = ""
    /// 待确认切换的目标 Agent（Bot 已有会话时弹出二次确认，防误触丢失当前会话）
    @State private var pendingSwitchAgent: ExternalAgent?
    /// 待确认设为总管的 Bot
    @State private var pendingMakeLeadBot: Bot?
    /// 待确认删除的 Bot
    @State private var pendingDeleteBot: Bot?
    /// 正在编辑的资料字段；默认只读，点编辑图标后才出现输入框
    @State private var editingField: ProfileField?
    @FocusState private var focusedField: ProfileField?

    private enum ProfileField { case name, summary, model }

    private static let avatarSize: CGFloat = DS.Avatar.sheet

    private var mirror: EngineMirror { connection.session.mirror }

    private var bot: Bot? {
        mirror.bots.first { $0.id == botId }
    }

    var body: some View {
        let _ = state.clientPreferences.language
        return VStack(spacing: 0) {
            SheetHeader(title: L("详细信息", "Details"), onClose: closeSheet)

            ScrollView {
                if let bot {
                    content(for: bot)
                } else {
                    Text(L("Bot 不存在", "Bot not found"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding(DS.Spacing.xxl)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .scrollEdgeEffectStyle(.soft, for: .all)
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .background(DS.Surface.pageBackground)
        .task(id: botId) {
            syncFields()
            await state.refreshBotStates(on: connection)
        }
        .task(id: [botId, bot?.agentId ?? ""]) {
            if let bot, mirror.agent(for: bot)?.integration.supportsUsageRefresh == true {
                await state.refreshBotUsage(botId: botId, on: connection)
            }
        }
        .onChange(of: bot?.agentId) { _, _ in syncModelField() }
        .onChange(of: bot?.model) { _, _ in syncModelField() }
        .onDisappear { saveAllEditableFields() }
        .modifier(BotInfoSheetConfirmationsModifier(
            pendingMakeLeadBot: $pendingMakeLeadBot,
            pendingSwitchAgent: $pendingSwitchAgent,
            pendingDeleteBot: $pendingDeleteBot,
            onMakeLead: { target in state.makeLead(target, on: connection) },
            onSwitchAgent: { targetAgent in
                if let bot { state.switchBotAgent(bot, to: targetAgent, on: connection) }
            },
            onDelete: { target, purgeData in deleteBot(target, purgeData: purgeData) }
        ))
    }

    /// 关闭 Sheet：先保存编辑中的资料字段，再通知上层收起
    private func closeSheet() {
        saveAllEditableFields()
        onClose()
    }

    /// 确认删除并收起 Sheet
    private func deleteBot(_ target: Bot, purgeData: Bool) {
        state.deleteBot(target, purgeData: purgeData, on: connection)
        onClose()
        onDeleted?()
    }

    private func content(for bot: Bot) -> some View {
        let runtimeStatus = mirror.status(of: bot)
        let runtime = runtimeStatus.state
        let agentName = mirror.agent(for: bot)?.name ?? bot.agentId
        let turnCount = runtimeStatus.turn ?? 0

        return VStack(alignment: .leading, spacing: 14) {
            // 顶部身份区：头像 + 名称 + Agent/状态/Lead 标记；非 Lead 时右侧放纯图标操作按钮
            HStack(spacing: DS.Spacing.sm) {
                HStack(spacing: DS.Spacing.xl) {
                    BotAvatar(bot: bot, size: Self.avatarSize, status: runtime)
                    VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                        HStack(spacing: DS.Spacing.sm) {
                            Text(bot.name)
                                .font(.headline)
                                .lineLimit(1)
                            if bot.isLead {
                                Text(L("总管", "Lead"))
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
                        if state.isMultiServer {
                            HStack(spacing: DS.Spacing.xs) {
                                Image(systemName: state.serverIcon(for: connection.id).symbolName)
                                Text(state.serverTitle(for: connection.id))
                            }
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                        }
                    }
                }
                Spacer(minLength: 0)
                if !bot.isLead {
                    HStack(spacing: DS.Spacing.xs) {
                        Button {
                            pendingMakeLeadBot = bot
                        } label: {
                            Image(systemName: "star")
                                .font(.subheadline)
                                .frame(width: DS.Control.smallIconButtonSize, height: DS.Control.smallIconButtonSize)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .hoverIconButton()
                        .accessibilityLabel(L("设为总管", "Set as Lead"))
                        .help(L("设为总管", "Set as Lead"))

                        Button(role: .destructive) {
                            pendingDeleteBot = bot
                        } label: {
                            Image(systemName: "trash")
                                .font(.subheadline)
                                .foregroundStyle(.red)
                                .frame(width: DS.Control.smallIconButtonSize, height: DS.Control.smallIconButtonSize)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .hoverIconButton()
                        .accessibilityLabel(L("删除 Bot", "Delete Bot"))
                        .help(L("删除 Bot", "Delete Bot"))
                    }
                }
            }

            Divider()

            // 精简可编辑资料（默认全部只读态，点编辑图标后再进入编辑）
            VStack(alignment: .leading, spacing: DS.Spacing.xl) {
                profileRow(.name, label: L("名称", "Name"), placeholder: L("Bot 名称", "Bot Name"), text: $nameInput)
                profileRow(.summary, label: L("简介", "Summary"), placeholder: L("添加简介", "Add a summary"), text: $summaryInput)
                agentSwitchRow(for: bot)
                modelSwitchRow(for: bot)
                if (mirror.agent(for: bot)?.integration ?? .codex).supportsEffort {
                    effortSwitchRow(for: bot)
                }
                if let usage = mirror.botUsages[bot.id] {
                    if let context = usage.contextUsedPercent {
                        usageRow(label: L("上下文", "Context"), value: "\(context)%")
                    }
                    if let fiveHour = usage.fiveHourUsedPercent {
                        usageRow(
                            label: L("5 小时用量", "5-Hour Usage"),
                            value: BotUsage.formatQuota(usedPercent: fiveHour, resetsAt: usage.fiveHourResetsAt)
                        )
                    }
                    if let sevenDay = usage.sevenDayUsedPercent {
                        usageRow(
                            label: L("7 天用量", "7-Day Usage"),
                            value: BotUsage.formatQuota(usedPercent: sevenDay, resetsAt: usage.sevenDayResetsAt)
                        )
                    }
                }
                hotKeyRow(for: bot)
            }

            Divider()

            // IM 渠道（默认只读一行，按需展开配置）
            BotIMSectionView(bot: bot, connection: connection, state: state)

            Divider()

            // Bot 级别可选内置 MCP 能力开关（默认折叠只占一行）
            BotToolGroupsSectionView(bot: bot, connection: connection, state: state)

            BotScheduleSectionView(bot: bot, connection: connection, state: state)

            let visibleSharedSkills = mirror.sharedSkills.filter { !MentionParser.hiddenInternalSkills.contains($0) }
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
        .frame(maxWidth: .infinity, alignment: .topLeading)
        // 点弹框里其他地方（不可聚焦区域不会让输入框失焦）也结束编辑
        .contentShape(Rectangle())
        .onTapGesture {
            if let editing = editingField { finishEditing(editing) }
        }
    }

    /// Agent 切换行：直接展示原生选择器，选中其他 Agent 时复用确认/切换流程
    private func agentSwitchRow(for bot: Bot) -> some View {
        let choices = mirror.switchableAgents(for: bot)
        let fallbackName = mirror.agent(for: bot)?.name ?? bot.agentId
        return HStack(spacing: DS.Spacing.md) {
            Text("Agent")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Spacer(minLength: DS.Spacing.xs)
            AgentPicker(
                agents: choices,
                selectedId: bot.agentId,
                fallbackName: fallbackName,
                isEnabled: choices.count > 1 && !(connection.session.isRemote && connection.session.remoteConnected != true)
            ) { target in
                if let editing = editingField { finishEditing(editing) }
                guard target.id != bot.agentId else { return }
                if mirror.isBotBusy(bot) {
                    state.switchBotAgent(bot, to: target, on: connection)
                } else if mirror.switchingAgentEndsConversation(bot) {
                    pendingSwitchAgent = target
                } else {
                    state.switchBotAgent(bot, to: target, on: connection)
                }
            }
        }
        .frame(minHeight: DS.Control.editableRowMinHeight)
    }

    /// 模型切换行：有服务端模型列表时用下拉选择，未就绪或探测失败时回退为输入框填写
    @ViewBuilder
    private func modelSwitchRow(for bot: Bot) -> some View {
        let catalog = mirror.agentModels[bot.agentId] ?? []
        let reported = mirror.botModels[bot.id]
        if !catalog.isEmpty {
            let options = BotModelPickerOptions.modelOptions(
                selectedModel: bot.model,
                catalog: catalog,
                reportedModel: reported
            )
            let selected = bot.model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? BotModelPickerOptions.defaultOptionId
            let isRemoteDisconnected = connection.session.isRemote && connection.session.remoteConnected != true
            HStack(spacing: DS.Spacing.md) {
                Text(L("模型", "Model"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer(minLength: DS.Spacing.xs)
                OptionPicker(
                    options: options,
                    selectedId: selected,
                    fallbackTitle: selected,
                    isEnabled: !isRemoteDisconnected
                ) { nextId in
                    if let editing = editingField { finishEditing(editing) }
                    let normalized: String? = nextId.isEmpty ? nil : nextId
                    guard normalized != bot.model else { return }
                    var updated = bot
                    updated.model = normalized
                    state.updateBot(updated, on: connection)
                }
            }
            .frame(minHeight: DS.Control.editableRowMinHeight)
        } else {
            let placeholder: String = if let reported, !reported.isEmpty {
                L("默认（\(reported)）", "Default (\(reported))")
            } else {
                L("默认（留空跟随 Agent 配置）", "Default (leave empty)")
            }
            profileRow(.model, label: L("模型", "Model"), placeholder: placeholder, text: $modelInput)
        }
    }

    /// 思考等级（effort）切换行：按当前 Agent CLI 支持的等级列出
    private func effortSwitchRow(for bot: Bot) -> some View {
        let integration = mirror.agent(for: bot)?.integration ?? .codex
        let options = BotModelPickerOptions.effortOptions(
            integration: integration,
            selectedEffort: bot.effort
        )
        let selected = bot.effort?.trimmingCharacters(in: .whitespacesAndNewlines) ?? BotModelPickerOptions.defaultOptionId
        let isRemoteDisconnected = connection.session.isRemote && connection.session.remoteConnected != true
        return HStack(spacing: DS.Spacing.md) {
            Text(L("思考等级", "Effort"))
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Spacer(minLength: DS.Spacing.xs)
            OptionPicker(
                options: options,
                selectedId: selected,
                fallbackTitle: selected,
                isEnabled: !isRemoteDisconnected
            ) { nextId in
                if let editing = editingField { finishEditing(editing) }
                let normalized: String? = nextId.isEmpty ? nil : nextId
                guard normalized != bot.effort else { return }
                var updated = bot
                updated.effort = normalized
                state.updateBot(updated, on: connection)
            }
        }
        .frame(minHeight: DS.Control.editableRowMinHeight)
    }

    /// 用量只读行：展示当前上下文或配额已用百分比及重置倒计时
    private func usageRow(label: String, value: String) -> some View {
        HStack(spacing: DS.Spacing.md) {
            Text(label)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .layoutPriority(1)
            Spacer(minLength: DS.Spacing.xs)
            Text(value)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
        }
        .frame(minHeight: DS.Control.editableRowMinHeight)
    }

    /// 全局快捷键行：直接放录制控件（点击即录制，自带清除与占用提示）
    private func hotKeyRow(for bot: Bot) -> some View {
        HStack(spacing: DS.Spacing.md) {
            Text(L("全局快捷键", "Global Shortcut"))
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Spacer(minLength: DS.Spacing.xs)
            BotHotKeyRecorder(state: state, bot: bot, connection: connection)
                .controlSize(.small)
        }
        .frame(minHeight: DS.Control.editableRowMinHeight)
    }

    private func profileRow(_ field: ProfileField, label: String, placeholder: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            if editingField == field {
                // 编辑态：输入框 + 右侧勾号确认（与只读态的编辑按钮同一位置）
                HStack(spacing: DS.Spacing.sm) {
                    profileTextField(placeholder: placeholder, text: text)
                        .focused($focusedField, equals: field)
                        .onSubmit { finishEditing(field) }
                        // 弹框里输入框刚出现时还没挂到窗口上，下一轮再聚焦才能生效
                        .onAppear { DispatchQueue.main.async { focusedField = field } }
                        .onChange(of: focusedField) { _, focused in
                            if focused != field { finishEditing(field) }
                        }
                    Button {
                        finishEditing(field)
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
        if field == .model {
            saveModelIfNeeded()
        } else {
            saveProfile()
        }
        if editingField == field { editingField = nil }
    }

    private func syncFields() {
        guard let bot else { return }
        nameInput = bot.name
        summaryInput = bot.summary ?? ""
        modelInput = bot.model ?? ""
    }

    private func syncModelField() {
        guard let bot, editingField != .model else { return }
        modelInput = bot.model ?? ""
    }

    private func saveAllEditableFields() {
        guard let bot else { return }
        var updated = bot
        var changed = false
        if nameInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            nameInput = bot.name
        } else if let profileUpdated = updated.updatingProfile(name: nameInput, summary: summaryInput) {
            updated = profileUpdated
            changed = true
        }
        let catalog = mirror.agentModels[bot.agentId] ?? []
        if catalog.isEmpty {
            let trimmed = modelInput.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalized: String? = trimmed.isEmpty ? nil : trimmed
            if normalized != updated.model {
                updated.model = normalized
                changed = true
            }
        }
        if changed { state.updateBot(updated, on: connection) }
    }

    private func saveProfile() {
        guard let bot else { return }
        if nameInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            nameInput = bot.name
            return
        }
        if let updated = bot.updatingProfile(name: nameInput, summary: summaryInput) { state.updateBot(updated, on: connection) }
    }

    private func saveModelIfNeeded() {
        guard let bot else { return }
        let catalog = mirror.agentModels[bot.agentId] ?? []
        guard catalog.isEmpty else { return }
        let trimmed = modelInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized: String? = trimmed.isEmpty ? nil : trimmed
        guard normalized != bot.model else { return }
        var updated = bot
        updated.model = normalized
        state.updateBot(updated, on: connection)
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
                state.updateBot(updated, on: connection)
            }
        )
    }
}
