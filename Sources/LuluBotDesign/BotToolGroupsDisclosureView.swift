import LuluBotCore
import SwiftUI

/// Bot 详情中的「内置能力」折叠区块纯视图组件（Mac 独立 Sheet 与 iOS 原生 Form 共用）
public struct BotToolGroupsDisclosureView: View {
    /// 生效时机统一提示文案（Mac 内联、iOS 作为 Section footer 复用）
    public static var effectFooterText: String {
        L("调整后在新会话或开启新话题后生效。", "Changes take effect in a new session or after starting a new topic.")
    }

    public let bot: Bot
    public let availableGroups: [BotToolGroup]
    @Binding public var isExpanded: Bool
    public let onToggleGroup: (BotToolGroup, Bool) -> Void

    public init(
        bot: Bot,
        isExpanded: Binding<Bool>,
        availableGroups: [BotToolGroup] = BotToolGroup.optionalGroups,
        onToggleGroup: @escaping (BotToolGroup, Bool) -> Void
    ) {
        self.bot = bot
        self._isExpanded = isExpanded
        self.availableGroups = availableGroups
        self.onToggleGroup = onToggleGroup
    }

    private var enabledCount: Int {
        availableGroups.filter { bot.isToolGroupEnabled($0) }.count
    }

    private func binding(for group: BotToolGroup) -> Binding<Bool> {
        Binding(
            get: { bot.isToolGroupEnabled(group) },
            set: { onToggleGroup(group, $0) }
        )
    }

    public var body: some View {
        #if os(iOS)
        DisclosureGroup(isExpanded: $isExpanded) {
            ForEach(availableGroups) { group in
                Toggle(isOn: binding(for: group)) {
                    Label {
                        VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                            Text(group.title)
                            Text(group.summary)
                                .font(DS.Typography.listMeta)
                                .foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: group.systemImage)
                            .foregroundStyle(Color.secondary)
                    }
                }
            }
        } label: {
            LabeledContent(L("内置能力", "Built-in Tools"), value: "\(enabledCount)/\(availableGroups.count)")
        }
        #else
        VStack(alignment: .leading, spacing: DS.Spacing.md) {
            // 不使用 withAnimation：Sheet 内高度变化直接随内容展开，
            // 叠加布局动画容易与 ScrollView 坐标跳动打架
            Button {
                isExpanded.toggle()
            } label: {
                HStack(spacing: DS.Spacing.sm) {
                    Text(L("内置能力", "Built-in Tools"))
                        .font(DS.Typography.sectionHeader)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    Text("\(enabledCount)/\(availableGroups.count)")
                        .font(DS.Typography.listMeta)
                        .foregroundStyle(.tertiary)
                        .monospacedDigit()
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .frame(width: DS.Control.disclosureChevronSize, height: DS.Control.disclosureChevronSize)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverTextButton()

            if isExpanded {
                VStack(alignment: .leading, spacing: DS.Spacing.sm) {
                    ForEach(availableGroups) { group in
                        HStack(spacing: DS.Spacing.sm) {
                            Image(systemName: group.systemImage)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .frame(width: DS.Avatar.xs)
                            Text(group.title)
                                .font(DS.Typography.listItemTitle)
                                .lineLimit(1)
                            Spacer(minLength: DS.Spacing.sm)
                            Toggle("", isOn: binding(for: group))
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.mini)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel(group.title)
                        .help(group.summary)
                    }
                    Text(Self.effectFooterText)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        #endif
    }
}

/// Bot 详情二次确认弹窗（设为总管 / 切换 Agent / 删除 Bot，Mac Sheet 与 iOS Form 共用）
public struct BotDetailConfirmationsModifier: ViewModifier {
    @Binding var pendingMakeLeadBot: Bot?
    @Binding var pendingSwitchAgent: ExternalAgent?
    @Binding var pendingDeleteBot: Bot?
    let onMakeLead: (Bot) -> Void
    let onSwitchAgent: (ExternalAgent) -> Void
    let onDelete: (Bot, Bool) -> Void

    public init(
        pendingMakeLeadBot: Binding<Bot?>,
        pendingSwitchAgent: Binding<ExternalAgent?>,
        pendingDeleteBot: Binding<Bot?>,
        onMakeLead: @escaping (Bot) -> Void,
        onSwitchAgent: @escaping (ExternalAgent) -> Void,
        onDelete: @escaping (Bot, Bool) -> Void
    ) {
        self._pendingMakeLeadBot = pendingMakeLeadBot
        self._pendingSwitchAgent = pendingSwitchAgent
        self._pendingDeleteBot = pendingDeleteBot
        self.onMakeLead = onMakeLead
        self.onSwitchAgent = onSwitchAgent
        self.onDelete = onDelete
    }

    public func body(content: Content) -> some View {
        content
            .alert(
                L("将「\(pendingMakeLeadBot?.name ?? "")」设为总管？", "Set \"\(pendingMakeLeadBot?.name ?? "")\" as Lead?"),
                isPresented: Binding(get: { pendingMakeLeadBot != nil }, set: { if !$0 { pendingMakeLeadBot = nil } }),
                presenting: pendingMakeLeadBot
            ) { target in
                Button(L("设为总管", "Set as Lead")) {
                    pendingMakeLeadBot = nil
                    onMakeLead(target)
                }
                Button(L("取消", "Cancel"), role: .cancel) { pendingMakeLeadBot = nil }
            } message: { target in
                Text(L("当前总管会转为普通成员，由「\(target.name)」接任总管。", "The current Lead will become a regular member, and \"\(target.name)\" will become the new Lead."))
            }
            .alert(
                L("切换为 \(pendingSwitchAgent?.name ?? "")？", "Switch to \(pendingSwitchAgent?.name ?? "")?"),
                isPresented: Binding(get: { pendingSwitchAgent != nil }, set: { if !$0 { pendingSwitchAgent = nil } }),
                presenting: pendingSwitchAgent
            ) { targetAgent in
                Button(L("切换并开启新话题", "Switch & Start New Topic")) {
                    pendingSwitchAgent = nil
                    onSwitchAgent(targetAgent)
                }
                Button(L("取消", "Cancel"), role: .cancel) { pendingSwitchAgent = nil }
            } message: { _ in
                Text(L("切换后会开启新话题，聊天记录和记忆都会保留。", "Switching the Agent starts a new topic. Chat history and memory are kept."))
            }
            .botDeleteAlert(pendingDelete: $pendingDeleteBot, onDelete: onDelete)
    }
}

public extension View {
    /// 删除 Bot 二次确认弹窗（Bot 详情与 Mac / iOS 对话列表右键/长按菜单共用）
    func botDeleteAlert(
        pendingDelete: Binding<Bot?>,
        onDelete: @escaping (Bot, Bool) -> Void
    ) -> some View {
        alert(
            L("删除「\(pendingDelete.wrappedValue?.name ?? "")」？", "Delete \"\(pendingDelete.wrappedValue?.name ?? "")\"?"),
            isPresented: Binding(
                get: { pendingDelete.wrappedValue != nil },
                set: { if !$0 { pendingDelete.wrappedValue = nil } }
            ),
            presenting: pendingDelete.wrappedValue
        ) { target in
            Button(L("仅删除记录", "Remove Bot Only"), role: .destructive) {
                onDelete(target, false)
                pendingDelete.wrappedValue = nil
            }
            Button(L("删除并清理目录和记忆", "Delete with Workspace & Memory"), role: .destructive) {
                onDelete(target, true)
                pendingDelete.wrappedValue = nil
            }
            Button(L("取消", "Cancel"), role: .cancel) { pendingDelete.wrappedValue = nil }
        } message: { _ in
            Text(L("可仅移除 Bot，或一并永久删除其文件与记忆。", "Remove only the Bot, or permanently delete its files and memory too."))
        }
    }
}
