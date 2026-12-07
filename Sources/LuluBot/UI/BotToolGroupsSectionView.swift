import LuluBotCore
import LuluBotDesign
import SwiftUI

/// Bot 详情浮层中的「内置能力」折叠区：默认折叠只占一行，展开后按 Bot 单独开关可选 MCP 工具组
struct BotToolGroupsSectionView: View {
    let bot: Bot
    @Bindable var state: AppState

    @State private var isExpanded = false

    private var enabledCount: Int {
        BotToolGroup.optionalGroups.filter { bot.isToolGroupEnabled($0) }.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.md) {
            Button {
                withAnimation(DS.Motion.quick) { isExpanded.toggle() }
            } label: {
                HStack(spacing: DS.Spacing.sm) {
                    Text(L("内置能力", "Built-in Tools"))
                        .font(DS.Typography.sectionHeader)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    Text("\(enabledCount)/\(BotToolGroup.optionalGroups.count)")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .monospacedDigit()
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverTextButton()

            if isExpanded {
                VStack(alignment: .leading, spacing: DS.Spacing.sm) {
                    ForEach(BotToolGroup.optionalGroups) { group in
                        HStack(spacing: DS.Spacing.sm) {
                            Image(systemName: group.systemImage)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .frame(width: DS.Avatar.xs)
                            Text(group.title)
                                .font(.subheadline)
                            Spacer(minLength: DS.Spacing.sm)
                            Toggle("", isOn: Binding(
                                get: { bot.isToolGroupEnabled(group) },
                                set: { state.updateBot(bot.togglingToolGroup(group, enabled: $0)) }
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
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}
