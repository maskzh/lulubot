import LuluBotCore
import SwiftUI

/// Bot 详情弹框中的「内置能力」折叠区块纯视图组件（与 AppState 解耦，便于离屏布局测试与在 NSPopover 内保持零抖动）
public struct BotToolGroupsDisclosureView: View {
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

    public var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.md) {
            // 不使用 withAnimation：外层 NSPopover 会根据 fittingSize 立刻调整窗口高度，
            // 若叠加 SwiftUI 布局动画会与弹窗 resize 坐标系打架导致整张弹框垂直跳动与鬼影挤压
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
                        .font(.caption)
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
                                .font(.subheadline)
                                .lineLimit(1)
                            Spacer(minLength: DS.Spacing.sm)
                            Toggle("", isOn: Binding(
                                get: { bot.isToolGroupEnabled(group) },
                                set: { onToggleGroup(group, $0) }
                            ))
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.mini)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel(group.title)
                        .help(group.summary)
                    }
                    Text(L("核心通信（回复、过程汇报）始终开启；调整后下次开启新话题时更新工具列表。", "Core messaging (reply & progress) is always enabled; tool list refreshes on a new topic."))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
