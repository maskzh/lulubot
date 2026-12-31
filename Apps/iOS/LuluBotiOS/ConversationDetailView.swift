import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI
import UIKit

/// 会话详情（同「信息」App 点顶部头像进入的详情页）：Bot 资料、Agent、Lead、定时任务与删除。
/// 数据与判断全部来自共享的 `EngineMirror`，操作即 server 请求，与 Mac 一致
struct ConversationDetailView: View {
    let session: EngineSession
    let serverName: String
    let conversationId: String

    @Environment(\.dismiss) private var dismiss
    @State private var pendingAgent: ExternalAgent?
    @State private var isConfirmingMakeLead = false
    @State private var isConfirmingDelete = false

    private var mirror: EngineMirror { session.mirror }

    var body: some View {
        Group {
            if let target = mirror.target(for: conversationId) {
                botForm(target.bot)
            } else {
                ContentUnavailableView(L("对话已删除", "Chat Deleted"), systemImage: "person.crop.circle.badge.xmark")
            }
        }
        .navigationTitle(L("详细信息", "Details"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let bot = mirror.target(for: conversationId)?.bot, !bot.isLead {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        dismissKeyboard()
                        isConfirmingMakeLead = true
                    } label: {
                        Image(systemName: "star")
                            .foregroundStyle(Color.primary)
                    }
                    .tint(.primary)
                    .accessibilityLabel(L("设为总管", "Set as Lead"))
                    .help(L("设为总管", "Set as Lead"))
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button(role: .close) { dismiss() }
            }
        }
    }

    // MARK: - Bot

    private func botForm(_ bot: Bot) -> some View {
        let status = mirror.status(of: bot)
        let schedules = mirror.schedules(for: bot)
        let toolGroups = BotToolGroup.availableGroups(magpieEnabled: mirror.serverSettings.magpieEnabled)
        let isDisconnected = session.isRemote && session.remoteConnected != true
        return Form {
            Section {
                VStack(spacing: DS.Spacing.md) {
                    BotAvatar(bot: bot, size: DS.Avatar.detail, status: status.state)
                    HStack(spacing: DS.Spacing.sm) {
                        Text(status.state.title)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        if bot.isLead {
                            Text(L("总管", "Lead"))
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(BrandTheme.accent)
                                .padding(.horizontal, DS.Spacing.sm)
                                .padding(.vertical, DS.Spacing.xxs)
                                .background(BrandTheme.subtleTintFill, in: Capsule())
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .listRowBackground(Color.clear)
            }
            Section(L("资料", "Profile")) {
                InlineEditableField(
                    label: L("名称", "Name"),
                    placeholder: L("名称", "Name"),
                    value: bot.name,
                    lineLimit: 1...1
                ) { newName in
                    if let updated = bot.updatingProfile(name: newName, summary: bot.summary ?? "") {
                        session.perform(.updateBot(updated))
                    }
                    return true
                }
                .id("\(bot.id)-name")
                InlineEditableField(
                    label: L("简介", "Summary"),
                    placeholder: L("简介", "Summary"),
                    value: bot.summary ?? "",
                    allowsEmpty: true
                ) { newSummary in
                    if let updated = bot.updatingProfile(name: bot.name, summary: newSummary) {
                        session.perform(.updateBot(updated))
                    }
                    return true
                }
                .id("\(bot.id)-summary")
            }
            Section {
                if !serverName.isEmpty {
                    LabeledContent(L("服务端", "Server")) {
                        Text(serverName)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                LabeledContent("Agent") {
                    let choices = mirror.switchableAgents(for: bot)
                    let fallbackName = mirror.agent(for: bot)?.name ?? bot.agentId
                    AgentPicker(
                        agents: choices,
                        selectedId: bot.agentId,
                        fallbackName: fallbackName,
                        isEnabled: choices.count > 1 && !isDisconnected
                    ) { agent in
                        guard agent.id != bot.agentId else { return }
                        if mirror.isBotBusy(bot) {
                            session.perform(.switchBotAgent(bot, agent: agent))
                        } else if mirror.switchingAgentEndsConversation(bot) {
                            pendingAgent = agent
                        } else {
                            session.perform(.switchBotAgent(bot, agent: agent))
                        }
                    }
                }
                // 用 HStack 而非 LabeledContent：避免超长模型名触发表单自动切换为上下两行布局
                HStack(spacing: DS.Spacing.md) {
                    Text(L("模型", "Model"))
                        .lineLimit(1)
                        .layoutPriority(1)
                    Spacer(minLength: DS.Spacing.xs)
                    let catalog = mirror.agentModels[bot.agentId] ?? []
                    let reported = mirror.botModels[bot.id]
                    if !catalog.isEmpty {
                        let options = BotModelPickerOptions.modelOptions(
                            selectedModel: bot.model,
                            catalog: catalog,
                            reportedModel: reported
                        )
                        let selected = bot.model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? BotModelPickerOptions.defaultOptionId
                        OptionPicker(
                            options: options,
                            selectedId: selected,
                            fallbackTitle: selected,
                            isEnabled: !isDisconnected
                        ) { nextId in
                            let normalized: String? = nextId.isEmpty ? nil : nextId
                            guard normalized != bot.model else { return }
                            var updated = bot
                            updated.model = normalized
                            session.perform(.updateBot(updated))
                        }
                    } else {
                        let placeholder: String = if let reported, !reported.isEmpty {
                            L("默认（\(reported)）", "Default (\(reported))")
                        } else {
                            L("默认", "Default")
                        }
                        InlineEditableField(
                            label: L("模型", "Model"),
                            placeholder: placeholder,
                            value: bot.model ?? "",
                            allowsEmpty: true,
                            lineLimit: 1...1,
                            alignment: .trailing
                        ) { newModel in
                            let normalized: String? = newModel.isEmpty ? nil : newModel
                            guard normalized != bot.model else { return true }
                            var updated = bot
                            updated.model = normalized
                            session.perform(.updateBot(updated))
                            return true
                        }
                        .id("\(bot.id)-model")
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .disabled(isDisconnected)
                    }
                }
                let effortIntegration = mirror.agent(for: bot)?.integration ?? .codex
                if effortIntegration.supportsEffort {
                    LabeledContent(L("思考等级", "Effort")) {
                        let options = BotModelPickerOptions.effortOptions(
                            integration: effortIntegration,
                            selectedEffort: bot.effort
                        )
                        let selected = bot.effort?.trimmingCharacters(in: .whitespacesAndNewlines) ?? BotModelPickerOptions.defaultOptionId
                        OptionPicker(
                            options: options,
                            selectedId: selected,
                            fallbackTitle: selected,
                            isEnabled: !isDisconnected
                        ) { nextId in
                            let normalized: String? = nextId.isEmpty ? nil : nextId
                            guard normalized != bot.effort else { return }
                            var updated = bot
                            updated.effort = normalized
                            session.perform(.updateBot(updated))
                        }
                    }
                }
                if let usage = mirror.botUsages[bot.id] {
                    if let context = usage.contextUsedPercent {
                        usageRow(L("上下文", "Context"), value: "\(context)%")
                    }
                    if let fiveHour = usage.fiveHourUsedPercent {
                        usageRow(
                            L("5 小时用量", "5-Hour Usage"),
                            value: BotUsage.formatQuota(usedPercent: fiveHour, resetsAt: usage.fiveHourResetsAt)
                        )
                    }
                    if let sevenDay = usage.sevenDayUsedPercent {
                        usageRow(
                            L("7 天用量", "7-Day Usage"),
                            value: BotUsage.formatQuota(usedPercent: sevenDay, resetsAt: usage.sevenDayResetsAt)
                        )
                    }
                }
            }
            Section {
                DisclosureGroup {
                    ForEach(toolGroups) { group in
                        Toggle(isOn: Binding(
                            get: { bot.isToolGroupEnabled(group) },
                            set: { session.perform(.updateBot(bot.togglingToolGroup(group, enabled: $0))) }
                        )) {
                            Label {
                                Text(group.title)
                            } icon: {
                                Image(systemName: group.systemImage)
                                    .foregroundStyle(Color.secondary)
                            }
                        }
                    }
                } label: {
                    let enabledCount = toolGroups.filter { bot.isToolGroupEnabled($0) }.count
                    LabeledContent(L("内置能力", "Built-in Tools"), value: "\(enabledCount)/\(toolGroups.count)")
                }
            } footer: {
                Text(L("调整后在新会话或开启新话题后生效。", "Changes take effect in a new session or after starting a new topic."))
            }
            if !schedules.isEmpty {
                scheduleSection(for: bot, schedules: schedules, isDisconnected: isDisconnected)
            }
            if !bot.isLead {
                Section {
                    Button(L("删除 Bot", "Delete Bot"), role: .destructive) {
                        dismissKeyboard()
                        isConfirmingDelete = true
                    }
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .task(id: [bot.id, bot.agentId]) {
            if mirror.agent(for: bot)?.integration.supportsUsageRefresh == true {
                session.perform(.refreshBotUsage(botId: bot.id))
            }
        }
        .alert(
            L("切换为 \(pendingAgent?.name ?? "")？", "Switch to \(pendingAgent?.name ?? "")?"),
            isPresented: Binding(get: { pendingAgent != nil }, set: { if !$0 { pendingAgent = nil } })
        ) {
            Button(L("切换并开启新话题", "Switch & Start New Topic")) {
                if let pendingAgent { session.perform(.switchBotAgent(bot, agent: pendingAgent)) }
            }
            Button(L("取消", "Cancel"), role: .cancel) {}
        } message: {
            Text(L("切换后会开启新话题，聊天记录和记忆都会保留。", "Switching the Agent starts a new topic. Chat history and memory are kept."))
        }
        .alert(L("将「\(bot.name)」设为总管？", "Set \"\(bot.name)\" as Lead?"), isPresented: $isConfirmingMakeLead) {
            Button(L("设为总管", "Set as Lead")) {
                session.perform(.makeLead(bot))
            }
            Button(L("取消", "Cancel"), role: .cancel) {}
        } message: {
            Text(L("当前总管会转为普通成员，由「\(bot.name)」接任总管。", "The current Lead will become a regular member, and \"\(bot.name)\" will become the new Lead."))
        }
        // 居中标准确认弹框（confirmationDialog 在 iOS 26 会呈现底部/气泡样式）
        .alert(L("删除「\(bot.name)」？", "Delete \"\(bot.name)\"?"), isPresented: $isConfirmingDelete) {
            Button(L("仅删除记录", "Remove Bot Only"), role: .destructive) {
                session.perform(.deleteBot(bot, purgeData: false))
                dismiss()
            }
            Button(L("删除并清理目录和记忆", "Delete with Workspace & Memory"), role: .destructive) {
                session.perform(.deleteBot(bot, purgeData: true))
                dismiss()
            }
            Button(L("取消", "Cancel"), role: .cancel) {}
        } message: {
            Text(L("可仅移除 Bot，或一并永久删除其文件与记忆。", "Remove only the Bot, or permanently delete its files and memory too."))
        }
    }

    /// 定时任务区块：标题左对齐；仅展示真实定时任务行，执行中/阻塞/异常状态放对应任务行右侧
    private func scheduleSection(for bot: Bot, schedules: [BotSchedule], isDisconnected: Bool) -> some View {
        Section {
            ForEach(schedules) { schedule in
                scheduleRow(schedule, activeStatus: mirror.activeRuntimeStatus(for: schedule, of: bot))
            }
        } header: {
            HStack(spacing: DS.Spacing.md) {
                Text(L("定时任务", "Scheduled Tasks"))
                Spacer(minLength: DS.Spacing.xs)
                if schedules.contains(where: { $0.sessionMode == .isolated }) {
                    ScheduleAgentMenu(bot: bot, agents: mirror.switchableAgents(for: bot)) { next in
                        var updated = bot
                        updated.scheduleAgentId = next
                        session.perform(.updateBot(updated))
                    }
                    .disabled(isDisconnected)
                }
            }
        }
    }

    /// 同「提醒事项」的行：状态圆点、名称、一行状态与右侧执行中状态；左滑暂停/删除，右滑立即执行
    private func scheduleRow(_ schedule: BotSchedule, activeStatus: BotRuntimeStatus?) -> some View {
        let badge = activeStatus.flatMap(ScheduleSessionBadge.make(from:))
        return HStack(spacing: DS.Spacing.lg) {
            Circle()
                .fill(schedule.statusColor)
                .frame(width: DS.Bubble.typingDotSize, height: DS.Bubble.typingDotSize)
            VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                Text(schedule.name)
                    .foregroundStyle(schedule.enabled ? .primary : .secondary)
                    .lineLimit(1)
                Text(schedule.statusSubtitle)
                    .font(.footnote)
                    .foregroundStyle(schedule.isFailed ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                    .lineLimit(1)
            }
            Spacer(minLength: DS.Spacing.sm)
            if let badge {
                ScheduleSessionStatusBadge(badge: badge)
                    .fixedSize()
            }
        }
        .contentShape(Rectangle())
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(L("删除", "Delete"), role: .destructive) { session.deleteSchedule(schedule) }
            Button(schedule.enabled ? L("暂停", "Pause") : L("启用", "Enable")) { session.toggleScheduleEnabled(schedule) }
                .tint(DS.SwipeAction.toggle)
        }
        .swipeActions(edge: .leading, allowsFullSwipe: false) {
            Button(L("立即执行", "Run Now")) { session.runScheduleNow(schedule) }
                .tint(DS.SwipeAction.primary)
        }
        .nativeContextActions {
            MenuModel.sectioned([
                [
                    .action(title: L("立即执行", "Run Now"), icon: .systemImage("bolt")) {
                        session.runScheduleNow(schedule)
                    },
                    .action(
                        title: schedule.enabled ? L("暂停", "Pause") : L("启用", "Enable"),
                        icon: .systemImage(schedule.enabled ? "pause" : "play")
                    ) {
                        session.toggleScheduleEnabled(schedule)
                    },
                ],
                [
                    .action(title: L("删除", "Delete"), icon: .systemImage("trash"), role: .destructive) {
                        session.deleteSchedule(schedule)
                    },
                ],
            ])
        }
    }

    private func usageRow(_ label: String, value: String) -> some View {
        LabeledContent(label) {
            Text(value)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
        }
    }

    private func dismissKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
}
