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
        .frame(width: 280)
        .task(id: botId) {
            syncFields()
            await state.refreshBotStates()
        }
        .onDisappear { saveProfile() }
    }

    private func content(for bot: Bot) -> some View {
        let runtime = state.status(of: bot).state
        let agentName = state.agent(for: bot)?.name ?? bot.agentId

        return VStack(alignment: .leading, spacing: 12) {
            // 顶部身份区：头像 + 名称 + Agent/状态/Lead 标记
            HStack(spacing: 10) {
                BotAvatar(bot: bot, size: Self.avatarSize)
                    .overlay(alignment: .bottomTrailing) {
                        BotStatusBadge(state: runtime, avatarSize: Self.avatarSize)
                            .offset(x: 1, y: 1)
                    }
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(bot.name)
                            .font(.headline)
                            .lineLimit(1)
                        if bot.isLead {
                            Text("Lead")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(BrandTheme.accent)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(BrandTheme.accent.opacity(0.14), in: Capsule())
                        }
                    }
                    Text("\(agentName) · \(runtime.title)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }

            Divider()

            // 精简可编辑资料
            VStack(alignment: .leading, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("名称")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("Bot 名称", text: $nameInput)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(saveProfile)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text("简介")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("添加简介", text: $summaryInput)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(saveProfile)
                }
                HStack(spacing: 8) {
                    Text("全局快捷键")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    BotHotKeyRecorder(state: state, bot: bot)
                        .controlSize(.small)
                }
            }

            // 精简基础元信息
            VStack(alignment: .leading, spacing: 5) {
                infoRow("会话", value: bot.herdrSessionName)
                infoRow("记忆", value: bot.memoryNamespace)
                HStack(spacing: 6) {
                    Text("目录")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 32, alignment: .leading)
                    Text(abbreviatedPath(bot.workspacePath))
                        .font(.caption)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .help(bot.workspacePath)
                    Spacer(minLength: 4)
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: bot.workspacePath)])
                    } label: {
                        Image(systemName: "folder")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help("在访达中显示")
                }
            }

            let visibleSharedSkills = state.sharedSkills.filter { !MentionParser.hiddenInternalSkills.contains($0) }
            if !visibleSharedSkills.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    Text("共享技能")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ForEach(visibleSharedSkills, id: \.self) { skill in
                        Toggle(skill, isOn: skillBinding(skill, for: bot))
                            .toggleStyle(.checkbox)
                            .font(.callout)
                    }
                }
            }
        }
        .padding(14)
    }

    private func infoRow(_ label: String, value: String) -> some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 32, alignment: .leading)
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
