import AppKit
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 首次启动引导：品牌欢迎 + 选择驱动的 Agent，创建 Lead「鹿鹿」后进入对话
struct OnboardingView: View {
    @Bindable var state: AppState

    /// 品牌图标边长
    private static let iconSize: CGFloat = 112
    /// 斑点装饰区域相对图标的倍数
    private static let spotsScale: CGFloat = 2.4
    /// 引导内容最大宽度
    private static let contentWidth: CGFloat = 380
    /// Agent 图标边长
    private static let agentIconSize: CGFloat = 26

    @State private var selectedAgentId: String?
    private var selectedAgent: ExternalAgent? {
        let installed = state.agents.filter(state.isAgentInstalled)
        return installed.first { $0.id == selectedAgentId } ?? installed.first
    }

    var body: some View {
        VStack(spacing: DS.Spacing.section + DS.Spacing.md) {
            hero
            agentList
            startButton
        }
        .frame(maxWidth: Self.contentWidth)
        .padding(DS.Spacing.section)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.windowBackground)
    }

    private var hero: some View {
        VStack(spacing: DS.Spacing.lg) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: Self.iconSize, height: Self.iconSize)
                .background {
                    FawnSpots().frame(width: Self.iconSize * Self.spotsScale, height: Self.iconSize * Self.spotsScale)
                }
                .padding(.bottom, DS.Spacing.sm)
            Text(L("你好，我是\(Bot.defaultLeadName)", "Hi, I'm \(Bot.defaultLeadName)"))
                .font(.largeTitle.weight(.bold))
            Text(L(
                "选一个 Agent 来驱动我。我会成为你的主助手，也负责帮你创建和管理其他 Bot。",
                "Pick an agent to power me. I'll be your primary assistant and help you create and manage other Bots."
            ))
            .font(.body)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var agentList: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.xs) {
            ForEach(state.agents) { agent in
                let isInstalled = state.isAgentInstalled(agent)
                Button {
                    selectedAgentId = agent.id
                } label: {
                    HStack(spacing: DS.Spacing.lg) {
                        AgentBrandIcon(agent: agent, size: Self.agentIconSize)
                        Text(agent.name)
                            .font(.body)
                        Spacer(minLength: DS.Spacing.md)
                        if !isInstalled {
                            Text(L("未安装", "Not Installed"))
                                .font(.subheadline)
                                .foregroundStyle(.tertiary)
                        } else if agent.id == selectedAgent?.id {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(BrandTheme.accent)
                        }
                    }
                    .padding(.horizontal, DS.Spacing.lg)
                    .padding(.vertical, DS.Spacing.md)
                    .background(
                        agent.id == selectedAgent?.id ? BrandTheme.selectionTintFill : AnyShapeStyle(.clear),
                        in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .hoverRow(in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous), isSelected: agent.id == selectedAgent?.id)
                .disabled(!isInstalled)
                .opacity(isInstalled ? 1 : 0.5)
            }

            if state.installedAgentIds.isEmpty {
                HStack(spacing: DS.Spacing.sm) {
                    Text(L(
                        "没有检测到已安装的 Agent，安装 Claude Code、Codex 或 Antigravity 后重新检测。",
                        "No agent found. Install Claude Code, Codex, or Antigravity, then check again."
                    ))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button(L("重新检测", "Check Again")) { state.refreshInstalledAgents(recheck: true) }
                        .controlSize(.small)
                }
                .padding(.horizontal, DS.Spacing.lg)
                .padding(.top, DS.Spacing.xs)
            }
        }
        .padding(DS.Spacing.xs)
        .background(.fill.quinary, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
    }

    private var startButton: some View {
        Button {
            if let agent = selectedAgent { state.createLead(agent: agent) }
        } label: {
            Text(L("开始使用", "Get Started"))
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.extraLarge)
        .tint(BrandTheme.accent)
        .keyboardShortcut(.defaultAction)
        .disabled(selectedAgent == nil)
    }
}
