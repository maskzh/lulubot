import AppKit
import AgentBotCore
import SwiftUI

/// Bot 信息：标准分组表单，名称与简介提交即保存
struct BotSettingsView: View {
    let botId: String
    @Bindable var state: AppState
    let onDeleted: () -> Void

    @State private var nameInput = ""
    @State private var summaryInput = ""
    @State private var showDeleteConfirm = false

    /// 顶部头像直径
    private static let avatarSize: CGFloat = 64

    private var bot: Bot? {
        state.bots.first { $0.id == botId }
    }

    var body: some View {
        Group {
            if let bot {
                form(for: bot)
            } else {
                ContentUnavailableView("Bot 不存在", systemImage: "person.slash")
            }
        }
        .task(id: botId) {
            syncFields()
            await state.refreshBotStates()
        }
        .onDisappear { saveProfile() }
    }

    private func form(for bot: Bot) -> some View {
        let runtime = state.status(of: bot).state
        let agentName = state.agent(for: bot)?.name ?? bot.agentId
        return Form {
            Section {
                VStack(spacing: 6) {
                    BotAvatar(bot: bot, size: Self.avatarSize)
                    Text(bot.name)
                        .font(.title3.weight(.semibold))
                    Text("\(agentName) · \(runtime.title)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }

            Section("资料") {
                TextField("名称", text: $nameInput)
                    .onSubmit(saveProfile)
                TextField("简介", text: $summaryInput, prompt: Text("一句话说明这个 Bot 擅长做什么"))
                    .onSubmit(saveProfile)
            }

            Section {
                if bot.isLead {
                    LabeledContent("Lead") {
                        Label("当前 Bot", systemImage: "checkmark.circle.fill")
                            .labelStyle(.titleAndIcon)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    LabeledContent("Lead") {
                        Button("设为 Lead") { state.makeLead(bot) }
                    }
                }
            } footer: {
                Text("Lead 是唯一能创建、修改和删除其他 Bot 的 Bot；在头像栏点「+」新建 Bot 时会交给它完成。")
            }

            Section("会话") {
                LabeledContent("Agent", value: agentName)
                LabeledContent("会话名称", value: bot.herdrSessionName)
                LabeledContent("记忆空间", value: bot.memoryNamespace)
                LabeledContent("工作目录") {
                    Text(bot.workspacePath)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .help(bot.workspacePath)
                }
                HStack {
                    Button("在终端中打开会话") { state.openAttachInTerminal(for: bot) }
                    Button("在访达中显示") {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: bot.workspacePath)])
                    }
                }
            }

            if !state.sharedSkills.isEmpty {
                Section("共享技能") {
                    ForEach(state.sharedSkills, id: \.self) { skill in
                        Toggle(skill, isOn: skillBinding(skill, for: bot))
                    }
                }
            }

            Section {
                Button("删除 Bot…", role: .destructive) { showDeleteConfirm = true }
                    .disabled(bot.isLead)
            } footer: {
                if bot.isLead {
                    Text("删除前先把 Lead 转交给其他 Bot。")
                }
            }
        }
        .formStyle(.grouped)
        .confirmationDialog("删除「\(bot.name)」？", isPresented: $showDeleteConfirm) {
            Button("删除", role: .destructive) {
                state.deleteBot(bot)
                onDeleted()
            }
        } message: {
            Text("只会移除 AgentBot 中的记录，工作目录仍保留在磁盘上。")
        }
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
