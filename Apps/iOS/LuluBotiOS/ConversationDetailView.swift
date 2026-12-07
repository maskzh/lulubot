import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 会话详情（同「信息」App 点顶部头像进入的详情页）：Bot 为资料、Agent、Lead、定时任务与删除；
/// 群为名称、成员与删除。数据与判断全部来自共享的 `EngineMirror`，操作即 server 请求，与 Mac 一致
struct ConversationDetailView: View {
    let session: EngineSession
    let conversationId: String

    @Environment(\.dismiss) private var dismiss
    @State private var nameInput = ""
    @State private var summaryInput = ""
    @State private var pendingAgent: ExternalAgent?
    @State private var isConfirmingMakeLead = false
    @State private var isConfirmingDelete = false

    private var mirror: EngineMirror { session.mirror }

    var body: some View {
        Group {
            switch mirror.target(for: conversationId) {
            case .bot(let bot)?: botForm(bot)
            case .group(let group)?: groupForm(group)
            case nil: ContentUnavailableView(L("会话已删除", "Conversation Deleted"), systemImage: "person.crop.circle.badge.xmark")
            }
        }
        .navigationTitle(L("详细信息", "Details"))
        .navigationBarTitleDisplayMode(.inline)
    }

    // MARK: - Bot

    private func botForm(_ bot: Bot) -> some View {
        let status = mirror.status(of: bot)
        let schedules = mirror.schedules(for: bot)
        let onlineScheduleSession = mirror.scheduleSessionStatuses[bot.id].flatMap { $0.state == .offline ? nil : $0 }
        return Form {
            Section {
                VStack(spacing: DS.Spacing.md) {
                    BotAvatar(bot: bot, size: DS.Avatar.xl * 2, status: status.state)
                    Text(status.state.title)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .listRowBackground(Color.clear)
            }
            Section(L("资料", "Profile")) {
                TextField(L("名称", "Name"), text: $nameInput)
                    .onSubmit { saveProfile(bot) }
                TextField(L("简介", "Summary"), text: $summaryInput, axis: .vertical)
                    .onSubmit { saveProfile(bot) }
            }
            Section {
                Picker("Agent", selection: Binding(
                    get: { bot.agentId },
                    set: { id in
                        guard id != bot.agentId, let agent = mirror.agents.first(where: { $0.id == id }) else { return }
                        if mirror.switchingAgentEndsConversation(bot) {
                            pendingAgent = agent
                        } else {
                            session.perform(.switchBotAgent(bot, agent: agent))
                        }
                    }
                )) {
                    ForEach(mirror.agents) { Text($0.name).tag($0.id) }
                }
            }
            Section {
                DisclosureGroup {
                    ForEach(BotToolGroup.optionalGroups) { group in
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
                    let enabledCount = BotToolGroup.optionalGroups.filter { bot.isToolGroupEnabled($0) }.count
                    LabeledContent(L("内置能力", "Built-in Tools"), value: "\(enabledCount)/\(BotToolGroup.optionalGroups.count)")
                }
            } footer: {
                Text(L("核心通信（回复、过程汇报）始终开启；调整后下次开启新话题时更新工具列表。", "Core messaging (reply & progress) is always enabled; tool list refreshes on a new topic."))
            }
            if !schedules.isEmpty || onlineScheduleSession != nil {
                scheduleSection(schedules: schedules, onlineSessionStatus: onlineScheduleSession)
            }
            Section {
                Button(L("删除 Bot", "Delete Bot"), role: .destructive) { isConfirmingDelete = true }
            }
        }
        .toolbar {
            if !bot.isLead {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        isConfirmingMakeLead = true
                    } label: {
                        Image(systemName: "star")
                            .foregroundStyle(Color.primary)
                    }
                    .tint(.primary)
                    .accessibilityLabel(L("设为 Lead", "Set as Lead"))
                    .help(L("设为 Lead", "Set as Lead"))
                }
            }
        }
        .onAppear {
            nameInput = bot.name
            summaryInput = bot.summary ?? ""
        }
        .onDisappear { saveProfile(bot) }
        .confirmationDialog(
            L("切换 Agent 会结束当前会话并开启新话题", "Switching the Agent ends the current session and starts a new topic"),
            isPresented: Binding(get: { pendingAgent != nil }, set: { if !$0 { pendingAgent = nil } }),
            titleVisibility: .visible
        ) {
            Button(L("切换并开启新话题", "Switch & Start New Topic")) {
                if let pendingAgent { session.perform(.switchBotAgent(bot, agent: pendingAgent)) }
            }
        }
        .alert(L("将「\(bot.name)」设为 Lead？", "Set \"\(bot.name)\" as Lead?"), isPresented: $isConfirmingMakeLead) {
            Button(L("设为 Lead", "Set as Lead")) {
                session.perform(.makeLead(bot))
            }
            Button(L("取消", "Cancel"), role: .cancel) {}
        } message: {
            Text(L("当前 Lead 会转为普通成员，由「\(bot.name)」接任 Lead。", "The current Lead will become a regular member, and \"\(bot.name)\" will become the new Lead."))
        }
        // 居中标准确认弹框（confirmationDialog 在 iOS 26 会呈现底部/气泡样式）
        .alert(L("删除「\(bot.name)」？", "Delete \"\(bot.name)\"?"), isPresented: $isConfirmingDelete) {
            Button(L("删除", "Delete"), role: .destructive) {
                session.perform(.deleteBot(bot))
                dismiss()
            }
            Button(L("取消", "Cancel"), role: .cancel) {}
        } message: {
            Text(L("只会移除 \(L10n.appName) 中的记录，工作目录仍保留在磁盘上。", "Only removes the Bot from \(L10n.appName); its workspace stays on disk."))
        }
    }

    /// 定时任务区块：与 Mac 对齐展示任务计数、后台定时会话状态与定时任务列表
    private func scheduleSection(schedules: [BotSchedule], onlineSessionStatus: BotRuntimeStatus?) -> some View {
        let sessionBadge = onlineSessionStatus.flatMap(ScheduleSessionBadge.make(from:))
        return Section {
            if let onlineSessionStatus, let sessionBadge,
               let detail = ScheduleSessionBadge.detailMessage(from: onlineSessionStatus) {
                HStack(spacing: DS.Spacing.lg) {
                    Circle()
                        .fill(sessionBadge.dotColor)
                        .frame(width: DS.Bubble.typingDotSize, height: DS.Bubble.typingDotSize)
                    VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                        Text(L("后台定时会话 · \(sessionBadge.label)", "Schedule Session · \(sessionBadge.label)"))
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(sessionBadge.textColor)
                        Text(detail)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
            } else if schedules.isEmpty, onlineSessionStatus != nil {
                Text(L("后台定时会话已就绪", "Background schedule session ready"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            ForEach(schedules) { scheduleRow($0) }
        } header: {
            HStack(spacing: DS.Spacing.sm) {
                Text(
                    schedules.isEmpty
                        ? L("定时任务", "Scheduled Tasks")
                        : L("定时任务（\(schedules.count)）", "Scheduled Tasks (\(schedules.count))")
                )
                Spacer(minLength: DS.Spacing.xs)
                if let sessionBadge {
                    ScheduleSessionStatusBadge(badge: sessionBadge)
                }
            }
        }
    }

    /// 同「提醒事项」的行：状态圆点、名称与一行状态；左滑删除 / 暂停，右滑立即执行
    private func scheduleRow(_ schedule: BotSchedule) -> some View {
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
                    .foregroundStyle(schedule.isFailed ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                    .lineLimit(1)
            }
        }
        .swipeActions(edge: .trailing) {
            Button(L("删除", "Delete"), role: .destructive) { session.perform(.deleteSchedule(schedule)) }
            Button(schedule.enabled ? L("暂停", "Pause") : L("启用", "Enable")) { session.perform(.toggleScheduleEnabled(schedule)) }
                .tint(.orange)
        }
        .swipeActions(edge: .leading) {
            Button(L("立即执行", "Run Now")) { session.perform(.runScheduleNow(schedule)) }
                .tint(BrandTheme.accent)
        }
        .contextMenu {
            Button(L("立即执行", "Run Now"), systemImage: "bolt") { session.perform(.runScheduleNow(schedule)) }
            Button(schedule.enabled ? L("暂停", "Pause") : L("启用", "Enable"), systemImage: schedule.enabled ? "pause" : "play") {
                session.perform(.toggleScheduleEnabled(schedule))
            }
            Button(L("删除", "Delete"), systemImage: "trash", role: .destructive) { session.perform(.deleteSchedule(schedule)) }
        } preview: {
            Text(schedule.statusDetail).padding()
        }
    }

    private func saveProfile(_ bot: Bot) {
        guard let current = mirror.bots.first(where: { $0.id == bot.id }) else { return }
        if let updated = current.updatingProfile(name: nameInput, summary: summaryInput) {
            session.perform(.updateBot(updated))
        } else if nameInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            nameInput = current.name
        }
    }

    // MARK: - 群

    private func groupForm(_ group: BotGroup) -> some View {
        let members = mirror.members(of: group)
        return Form {
            Section {
                VStack(spacing: DS.Spacing.md) {
                    GroupAvatar(members: members, size: DS.Avatar.xl * 2)
                    Text(L("\(members.count) 位成员", "\(members.count) members"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .listRowBackground(Color.clear)
            }
            Section(L("名称", "Name")) {
                TextField(L("群名称", "Group Name"), text: $nameInput)
                    .onSubmit { renameGroup(group) }
            }
            Section {
                ForEach(members) { bot in
                    Label {
                        Text(bot.name)
                    } icon: {
                        BotAvatar(bot: bot, size: DS.Avatar.lg)
                    }
                    .swipeActions {
                        Button(L("移除", "Remove"), role: .destructive) { session.perform(.removeMember(bot, group: group)) }
                    }
                }
            } header: {
                Text(L("成员", "Members"))
            } footer: {
                Text(L("在输入框里 @ 群外的 Bot 即可拉它进群。", "@ a Bot outside the group in the message field to add it."))
            }
            Section {
                Button(L("删除群聊", "Delete Group"), role: .destructive) { isConfirmingDelete = true }
            }
        }
        .onAppear { nameInput = group.name }
        .onDisappear { renameGroup(group) }
        .confirmationDialog(L("删除「\(group.name)」？", "Delete \"\(group.name)\"?"), isPresented: $isConfirmingDelete, titleVisibility: .visible) {
            Button(L("删除", "Delete"), role: .destructive) {
                session.perform(.deleteGroup(group))
                dismiss()
            }
        }
    }

    private func renameGroup(_ group: BotGroup) {
        let name = nameInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let current = mirror.groups.first(where: { $0.id == group.id }) else { return }
        if name.isEmpty {
            nameInput = current.name
        } else if name != current.name {
            session.perform(.renameGroup(current, name: name))
        }
    }
}
