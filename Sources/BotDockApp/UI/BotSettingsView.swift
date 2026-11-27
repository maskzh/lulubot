import AppKit
import BotDockCore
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
        let runtime = state.botStates[bot.id] ?? .offline
        return Form {
            Section {
                VStack(spacing: 6) {
                    BotAvatar(bot: bot, size: Self.avatarSize)
                    Text(bot.name)
                        .font(.title3.weight(.semibold))
                    Text("\(bot.engine.displayName) · \(runtime.title)")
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

            Section("会话") {
                LabeledContent("Agent", value: bot.engine.displayName)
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
            }
        }
        .formStyle(.grouped)
        .confirmationDialog("删除「\(bot.name)」？", isPresented: $showDeleteConfirm) {
            Button("删除", role: .destructive) {
                state.deleteBot(bot)
                onDeleted()
            }
        } message: {
            Text("只会移除 BotDock 中的记录，工作目录仍保留在磁盘上。")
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
        updated.isOnboarding = false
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
