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
    @State private var isToolGroupsExpanded = false
    @State private var pendingMakeLeadBot: Bot?
    @State private var pendingDeleteBot: Bot?
    @State private var inspectingSchedule: BotSchedule?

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
                        pendingMakeLeadBot = bot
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
        let isDisconnected = session.isRemoteDisconnected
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
                        let selected = BotModelPickerOptions.selectedOptionId(from: bot.model)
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
                        let placeholder = BotModelPickerOptions.fallbackPlaceholder(reportedModel: reported)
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
                        let selected = BotModelPickerOptions.selectedOptionId(from: bot.effort)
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
                    ForEach(usage.displayItems) { item in
                        usageRow(item.label, value: item.value)
                    }
                }
            }
            Section {
                BotToolGroupsDisclosureView(
                    bot: bot,
                    isExpanded: $isToolGroupsExpanded,
                    availableGroups: toolGroups
                ) { group, enabled in
                    session.perform(.updateBot(bot.togglingToolGroup(group, enabled: enabled)))
                }
            } footer: {
                Text(BotToolGroupsDisclosureView.effectFooterText)
            }
            if !schedules.isEmpty {
                scheduleSection(for: bot, schedules: schedules, isDisconnected: isDisconnected)
            }
            if !bot.isLead {
                Section {
                    Button(L("删除 Bot", "Delete Bot"), role: .destructive) {
                        dismissKeyboard()
                        pendingDeleteBot = bot
                    }
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .task(id: conversationId) {
            _ = try? await session.request(.refreshBotStates)
        }
        .task(id: [bot.id, bot.agentId]) {
            if mirror.agent(for: bot)?.integration.supportsUsageRefresh == true {
                session.perform(.refreshBotUsage(botId: bot.id))
            }
        }
        .modifier(BotDetailConfirmationsModifier(
            pendingMakeLeadBot: $pendingMakeLeadBot,
            pendingSwitchAgent: $pendingAgent,
            pendingDeleteBot: $pendingDeleteBot,
            onMakeLead: { session.perform(.makeLead($0)) },
            onSwitchAgent: { session.perform(.switchBotAgent(bot, agent: $0)) },
            onDelete: { target, purgeData in
                session.perform(.deleteBot(target, purgeData: purgeData))
                dismiss()
            }
        ))
        .textDetailPopover(
            isPresented: Binding(get: { inspectingSchedule != nil }, set: { if !$0 { inspectingSchedule = nil } }),
            text: inspectingSchedule?.statusDetail ?? ""
        ) {
            Label(L("定时任务详情", "Schedule Details"), systemImage: "clock")
                .font(.headline)
        }
    }

    /// 定时任务区块：标题左对齐；仅展示真实定时任务行，执行中/阻塞/异常状态放对应任务行右侧
    private func scheduleSection(for bot: Bot, schedules: [BotSchedule], isDisconnected: Bool) -> some View {
        Section {
            ForEach(schedules) { schedule in
                scheduleRow(schedule, of: bot, activeStatus: mirror.activeRuntimeStatus(for: schedule, of: bot))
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

    /// 同「提醒事项」的行：状态圆点、名称、一行状态与右侧执行中状态；轻点看详情，左滑暂停/删除，右滑立即执行，长按可进 Rex
    private func scheduleRow(_ schedule: BotSchedule, of bot: Bot, activeStatus: BotRuntimeStatus?) -> some View {
        let badge = activeStatus.flatMap(ScheduleSessionBadge.make(from:))
        let canOpenRex = mirror.onlineScheduleSessionStatus(for: schedule) != nil
            && mirror.sessionTerminalEntry(platform: .iOS) != nil
        let scheduleThreadId = schedule.threadId ?? (schedule.sessionMode == .isolated ? "thread-\(schedule.id)" : bot.id)
        return Button {
            inspectingSchedule = schedule
        } label: {
            HStack(spacing: DS.Spacing.lg) {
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
        }
        .buttonStyle(.plain)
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
            var primaryActions: [MenuElement] = [
                .action(title: L("查看详情", "View Details"), icon: .systemImage("info.circle")) {
                    inspectingSchedule = schedule
                },
            ]
            if canOpenRex {
                primaryActions.append(.action(
                    title: SessionTerminalEntry.rex.openTitle,
                    icon: .systemImage(SessionTerminalEntry.symbolName)
                ) {
                    session.openInRex(bot, threadId: scheduleThreadId)
                })
            }
            return MenuModel.sectioned([
                primaryActions,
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
