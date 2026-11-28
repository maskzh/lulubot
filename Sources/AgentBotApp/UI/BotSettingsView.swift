import AppKit
import AgentBotCore
import SwiftUI

/// 精简 Bot 信息向下弹出框：点击顶部当前 Bot 胶囊展开，编辑名称/简介与查看基础信息，操作收纳到「更多」菜单
struct BotInfoPopover: View {
    let botId: String
    @Bindable var state: AppState

    @State private var nameInput = ""
    @State private var summaryInput = ""

    private static let avatarSize: CGFloat = 46

    private var bot: Bot? {
        state.bots.first { $0.id == botId }
    }

    var body: some View {
        Group {
            if let bot {
                content(for: bot)
            } else {
                Text("Bot 不存在")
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
                            .offset(x: 1, y: 1)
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
                            Text("· \(turnCount) 轮")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    if let sessionTitle = runtimeStatus.title {
                        Text(sessionTitle)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }

            Divider()

            // 精简可编辑资料
            VStack(alignment: .leading, spacing: DS.Spacing.xl) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("名称")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("Bot 名称", text: $nameInput)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(saveProfile)
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text("简介")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("添加简介", text: $summaryInput)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(saveProfile)
                }
                HStack(spacing: DS.Spacing.md) {
                    Text("全局快捷键")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: DS.Spacing.xs)
                    BotHotKeyRecorder(state: state, bot: bot)
                        .controlSize(.small)
                }
            }

            Divider()

            // 精简基础元信息与会话上下文重置
            VStack(alignment: .leading, spacing: DS.Spacing.md) {
                HStack(spacing: DS.Spacing.md) {
                    Text("会话")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 36, alignment: .leading)
                    Text(bot.herdrSessionName)
                        .font(.caption)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    Spacer(minLength: DS.Spacing.xs)
                    Button("重置上下文") {
                        state.resetBotContext(bot)
                    }
                    .controlSize(.mini)
                    .buttonStyle(.bordered)
                    .help("结束当前 Agent 会话并开启新上下文，保留聊天记录与长期记忆")
                }
                if turnCount >= 30 {
                    Text("当前会话已累计 \(turnCount) 轮，可重置上下文以保持响应轻量。")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
                infoRow("记忆", value: bot.memoryNamespace)
                HStack(spacing: DS.Spacing.md) {
                    Text("目录")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 36, alignment: .leading)
                    Text(abbreviatedPath(bot.workspacePath))
                        .font(.caption)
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
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("在访达中显示")
                    .help("在访达中显示")
                }
            }

            let activeSubagents = state.subagents(for: bot)
            if !activeSubagents.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: DS.Spacing.md) {
                    Text("运行中的子 Agent（\(activeSubagents.count)）")
                        .font(DS.Typography.sectionHeader)
                        .foregroundStyle(.secondary)
                    ForEach(activeSubagents) { sub in
                        HStack(spacing: DS.Spacing.md) {
                            Circle()
                                .fill(sub.status.state.color)
                                .frame(width: 7, height: 7)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(sub.name)
                                    .font(.caption.weight(.medium))
                                    .lineLimit(1)
                                Text("\(sub.agentId) · \(URL(fileURLWithPath: sub.cwd).lastPathComponent)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: DS.Spacing.xs)
                            Button {
                                state.openSubagentInTerminal(sub)
                            } label: {
                                Image(systemName: "terminal")
                                    .font(.caption)
                            }
                            .buttonStyle(.borderless)
                            .foregroundStyle(.secondary)
                            .help("在终端中查看")
                            Button {
                                state.stopSubagent(sub)
                            } label: {
                                Image(systemName: "stop.circle")
                                    .font(.caption)
                            }
                            .buttonStyle(.borderless)
                            .foregroundStyle(.secondary)
                            .help("停止子 Agent")
                        }
                    }
                }
            }

            let visibleSharedSkills = state.sharedSkills.filter { !MentionParser.hiddenInternalSkills.contains($0) }
            if !visibleSharedSkills.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: DS.Spacing.md) {
                    Text("共享技能")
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
    }

    private func infoRow(_ label: String, value: String) -> some View {
        HStack(spacing: DS.Spacing.md) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 36, alignment: .leading)
            Text(value)
                .font(.caption)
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
