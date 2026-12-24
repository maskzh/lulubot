import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI
import UIKit

/// 会话详情（同「信息」App 点顶部头像进入的详情页）：Bot 为资料、Agent、Lead、定时任务与删除；
/// 群为名称、成员与删除。数据与判断全部来自共享的 `EngineMirror`，操作即 server 请求，与 Mac 一致
struct ConversationDetailView: View {
    let session: EngineSession
    let serverName: String
    let conversationId: String

    /// Bot 详情页可编辑文本字段（用于统一焦点追踪、键盘工具栏与失焦保存）
    private enum EditableField: Hashable {
        case name
        case summary
        case model
    }

    @Environment(\.dismiss) private var dismiss
    @State private var nameInput = ""
    @State private var summaryInput = ""
    @State private var modelInput = ""
    @FocusState private var focusedField: EditableField?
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
        let toolGroups = BotToolGroup.availableGroups(magpieEnabled: mirror.serverSettings.magpieEnabled)
        return Form {
            Section {
                VStack(spacing: DS.Spacing.md) {
                    BotAvatar(bot: bot, size: DS.Avatar.detail, status: status.state)
                    Text(status.state.title)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .listRowBackground(Color.clear)
            }
            Section(L("资料", "Profile")) {
                TextField(L("名称", "Name"), text: $nameInput)
                    .focused($focusedField, equals: .name)
                    .submitLabel(.done)
                    .onSubmit { dismissKeyboard(for: bot) }
                TextField(L("简介", "Summary"), text: $summaryInput, axis: .vertical)
                    .focused($focusedField, equals: .summary)
                    .onSubmit { dismissKeyboard(for: bot) }
            }
            Section {
                if !serverName.isEmpty {
                    LabeledContent(L("服务器", "Server")) {
                        Text(serverName)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                LabeledContent("Agent") {
                    AgentPicker(
                        agents: mirror.agents,
                        selectedId: bot.agentId,
                        fallbackName: bot.agentId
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
                            fallbackTitle: selected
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
                        TextField(placeholder, text: $modelInput)
                            .focused($focusedField, equals: .model)
                            .multilineTextAlignment(.trailing)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .submitLabel(.done)
                            .onSubmit { dismissKeyboard(for: bot) }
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
                            fallbackTitle: selected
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
                Text(L("核心通信（回复、过程汇报）始终开启；调整后下次开启新话题时更新工具列表。", "Core messaging (reply & progress) is always enabled; tool list refreshes on a new topic."))
            }
            if !schedules.isEmpty {
                scheduleSection(for: bot, schedules: schedules)
            }
            Section {
                Button(L("删除 Bot", "Delete Bot"), role: .destructive) {
                    dismissKeyboard(for: bot)
                    isConfirmingDelete = true
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .background(
            KeyboardDismissTapBridge(isActive: focusedField != nil) {
                dismissKeyboard(for: bot)
            }
        )
        .toolbar {
            if !bot.isLead {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        dismissKeyboard(for: bot)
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
            // 多行「简介」回车用于换行，提供键盘上方原生「完成」按钮主动失焦收起键盘
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button(L("完成", "Done")) {
                    dismissKeyboard(for: bot)
                }
                .fontWeight(.semibold)
            }
        }
        .task(id: bot.id) {
            if mirror.agent(for: bot)?.integration == .agy {
                session.perform(.refreshBotUsage(botId: bot.id))
            }
        }
        .onAppear {
            nameInput = bot.name
            summaryInput = bot.summary ?? ""
            modelInput = bot.model ?? ""
        }
        .onChange(of: focusedField) { previous, _ in
            guard let previous else { return }
            commitField(previous, for: bot)
        }
        .onChange(of: bot.agentId) { _, _ in modelInput = bot.model ?? "" }
        .onChange(of: bot.model) { _, next in modelInput = next ?? "" }
        .onDisappear {
            saveAllEditableFields(bot)
        }
        .alert(
            L("切换 Agent？", "Switch Agent?"),
            isPresented: Binding(get: { pendingAgent != nil }, set: { if !$0 { pendingAgent = nil } })
        ) {
            Button(L("切换并开启新话题", "Switch & Start New Topic")) {
                if let pendingAgent { session.perform(.switchBotAgent(bot, agent: pendingAgent)) }
            }
            Button(L("取消", "Cancel"), role: .cancel) {}
        } message: {
            Text(L("切换 Agent 会结束当前会话并开启新话题。", "Switching the Agent ends the current session and starts a new topic."))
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
            Text(L("可仅移除记录（保留工作目录与长期记忆），或连同托管工作目录和专属长期记忆一并永久清理。", "Remove only the Bot entry (keeping its workspace and memory), or permanently delete its managed workspace and dedicated long-term memory as well."))
        }
    }

    /// 定时任务区块：标题左对齐；仅展示真实定时任务行，执行中/阻塞/异常状态放对应任务行右侧
    private func scheduleSection(for bot: Bot, schedules: [BotSchedule]) -> some View {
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
            Button(L("删除", "Delete"), role: .destructive) { session.perform(.deleteSchedule(schedule)) }
            Button(schedule.enabled ? L("暂停", "Pause") : L("启用", "Enable")) { session.perform(.toggleScheduleEnabled(schedule)) }
                .tint(.orange)
        }
        .swipeActions(edge: .leading, allowsFullSwipe: false) {
            Button(L("立即执行", "Run Now")) { session.perform(.runScheduleNow(schedule)) }
                .tint(BrandTheme.accent)
        }
        .nativeContextActions {
            MenuModel(elements: [
                .action(title: L("立即执行", "Run Now"), icon: .systemImage("bolt")) {
                    session.perform(.runScheduleNow(schedule))
                },
                .action(
                    title: schedule.enabled ? L("暂停", "Pause") : L("启用", "Enable"),
                    icon: .systemImage(schedule.enabled ? "pause" : "play")
                ) {
                    session.perform(.toggleScheduleEnabled(schedule))
                },
                .action(title: L("删除", "Delete"), icon: .systemImage("trash"), role: .destructive) {
                    session.perform(.deleteSchedule(schedule))
                }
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

    /// 主动结束文本输入并收起键盘（由焦点离开回调触发提交；焦点未同步时兜底保存）
    private func dismissKeyboard(for bot: Bot) {
        let hadFocus = focusedField != nil
        focusedField = nil
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        if !hadFocus {
            saveAllEditableFields(bot)
        }
    }

    /// 焦点离开某个输入框时按字段提交保存
    private func commitField(_ field: EditableField, for bot: Bot) {
        switch field {
        case .name, .summary:
            saveProfile(bot)
        case .model:
            saveModel(bot)
        }
    }

    private func saveAllEditableFields(_ bot: Bot) {
        guard let current = mirror.bots.first(where: { $0.id == bot.id }) else { return }
        var updated = current
        var changed = false
        if nameInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            nameInput = current.name
        } else if let profileUpdated = updated.updatingProfile(name: nameInput, summary: summaryInput) {
            updated = profileUpdated
            changed = true
        }
        let catalog = mirror.agentModels[current.agentId] ?? []
        if catalog.isEmpty {
            let trimmed = modelInput.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalized: String? = trimmed.isEmpty ? nil : trimmed
            if normalized != updated.model {
                updated.model = normalized
                changed = true
            }
        }
        if changed { session.perform(.updateBot(updated)) }
    }

    private func saveProfile(_ bot: Bot) {
        guard let current = mirror.bots.first(where: { $0.id == bot.id }) else { return }
        if let updated = current.updatingProfile(name: nameInput, summary: summaryInput) {
            session.perform(.updateBot(updated))
        } else if nameInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            nameInput = current.name
        }
    }

    private func saveModel(_ bot: Bot) {
        guard let current = mirror.bots.first(where: { $0.id == bot.id }) else { return }
        let catalog = mirror.agentModels[current.agentId] ?? []
        guard catalog.isEmpty else { return }
        let trimmed = modelInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized: String? = trimmed.isEmpty ? nil : trimmed
        guard normalized != current.model else { return }
        var updated = current
        updated.model = normalized
        session.perform(.updateBot(updated))
    }

    // MARK: - 群

    private func groupForm(_ group: BotGroup) -> some View {
        let members = mirror.members(of: group)
        return Form {
            Section {
                VStack(spacing: DS.Spacing.md) {
                    GroupAvatar(members: members, size: DS.Avatar.detail)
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
                if !serverName.isEmpty {
                    LabeledContent(L("服务器", "Server")) {
                        Text(serverName)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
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
        .alert(L("删除「\(group.name)」？", "Delete \"\(group.name)\"?"), isPresented: $isConfirmingDelete) {
            Button(L("删除", "Delete"), role: .destructive) {
                session.perform(.deleteGroup(group))
                dismiss()
            }
            Button(L("取消", "Cancel"), role: .cancel) {}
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

/// 表单空白区轻点收起键盘桥接：在当前页宿主视图上挂载不吞触摸的点击手势，
/// 仅在输入框已聚焦且触摸未落在文本输入或原生控件内时主动失焦
private struct KeyboardDismissTapBridge: UIViewRepresentable {
    let isActive: Bool
    let onDismiss: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(isActive: isActive, onDismiss: onDismiss)
    }

    func makeUIView(context: Context) -> AnchorView {
        let view = AnchorView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        view.onWindowChange = { [weak coordinator = context.coordinator] anchor in
            coordinator?.attachIfNeeded(from: anchor)
        }
        return view
    }

    func updateUIView(_ uiView: AnchorView, context: Context) {
        context.coordinator.isActive = isActive
        context.coordinator.onDismiss = onDismiss
        context.coordinator.attachIfNeeded(from: uiView)
    }

    static func dismantleUIView(_ uiView: AnchorView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class AnchorView: UIView {
        var onWindowChange: ((AnchorView) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            onWindowChange?(self)
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var isActive: Bool
        var onDismiss: () -> Void
        private weak var attachedView: UIView?
        private var tapRecognizer: UITapGestureRecognizer?

        init(isActive: Bool, onDismiss: @escaping () -> Void) {
            self.isActive = isActive
            self.onDismiss = onDismiss
        }

        func attachIfNeeded(from anchor: UIView) {
            guard anchor.window != nil,
                  let hostView = Self.hostingRootView(from: anchor),
                  attachedView !== hostView else { return }
            detach()
            let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap))
            tap.cancelsTouchesInView = false
            tap.delegate = self
            hostView.addGestureRecognizer(tap)
            attachedView = hostView
            tapRecognizer = tap
        }

        func detach() {
            if let tapRecognizer {
                attachedView?.removeGestureRecognizer(tapRecognizer)
            }
            attachedView = nil
            tapRecognizer = nil
        }

        @objc private func handleTap() {
            guard isActive else { return }
            onDismiss()
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard isActive else { return false }
            return !Self.isInteractiveOrTextInput(touch.view)
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }

        /// 查找所属 UIViewController 的根视图，使手势仅覆盖当前详情页内容区
        private static func hostingRootView(from view: UIView) -> UIView? {
            var responder: UIResponder? = view
            while let current = responder {
                if let controller = current as? UIViewController {
                    return controller.view
                }
                responder = current.next
            }
            return nil
        }

        /// 判断触摸是否落在文本输入或原生控件内，避免打断光标定位、输入框切换与菜单弹出
        private static func isInteractiveOrTextInput(_ view: UIView?) -> Bool {
            var current = view
            while let candidate = current {
                if candidate is UITextInput || candidate is UIControl {
                    return true
                }
                current = candidate.superview
            }
            return false
        }
    }
}
