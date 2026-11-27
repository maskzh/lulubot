import AppKit
import BotDockCore
import SwiftUI

/// 极简原生 Bot 详情与设置页：完全使用标准 Form(.grouped)，无任何自定义顶栏布局算术
struct BotSettingsView: View {
    let botId: String
    @Bindable var state: AppState
    let onDeleted: () -> Void

    @State private var nameInput = ""
    @State private var summaryInput = ""
    @State private var showDeleteConfirm = false
    @State private var savedHint: String?

    private var bot: Bot? {
        state.bots.first { $0.id == botId }
    }

    var body: some View {
        Group {
            if let bot {
                formContent(for: bot)
            } else {
                ContentUnavailableView("Bot 不存在", systemImage: "person.slash")
            }
        }
        .task(id: botId) {
            syncFields()
            await state.refreshBotStates()
        }
    }

    private func formContent(for bot: Bot) -> some View {
        let runtimeState = state.botStates[bot.id] ?? .offline
        return Form {
            Section {
                HStack(spacing: 12) {
                    BotAvatar(bot: bot, size: 42)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(bot.name)
                            .font(.headline)
                        HStack(spacing: 5) {
                            Circle()
                                .fill(runtimeState.color)
                                .frame(width: 7, height: 7)
                            Text("\(bot.engine.executableName) · \(runtimeState.title)")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer()
                    Button("终端", systemImage: "terminal") {
                        state.openAttachInTerminal(for: bot)
                    }
                    .buttonStyle(.glass)
                    Button("目录", systemImage: "folder") {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: bot.workspacePath)])
                    }
                    .buttonStyle(.glass)
                }
                .padding(.vertical, 4)

                TextField("名称", text: $nameInput)
                TextField("职责简介", text: $summaryInput, prompt: Text("一句话说明这个 Bot 擅长做什么"))
            } header: {
                Text("基本设定")
            } footer: {
                HStack {
                    if let savedHint {
                        Text(savedHint)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("保存修改") {
                        saveProfile(for: bot)
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(nameInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }

            Section("会话与工作区") {
                LabeledContent("会话名", value: bot.herdrSessionName)
                LabeledContent("记忆空间", value: bot.memoryNamespace)
                LabeledContent("工作目录") {
                    Text(bot.workspacePath)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(bot.workspacePath)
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
                Button("删除此 Bot…", role: .destructive) {
                    showDeleteConfirm = true
                }
            }
        }
        .formStyle(.grouped)
        .confirmationDialog("删除 Bot「\(bot.name)」？", isPresented: $showDeleteConfirm) {
            Button("删除", role: .destructive) {
                state.deleteBot(bot)
                onDeleted()
            }
        } message: {
            Text("仅移除 BotDock 记录，磁盘上的工作目录仍会保留。")
        }
    }

    private func syncFields() {
        guard let bot else { return }
        nameInput = bot.name
        summaryInput = bot.summary ?? ""
        savedHint = nil
    }

    private func saveProfile(for bot: Bot) {
        let trimmedName = nameInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return }
        let trimmedSummary = summaryInput.trimmingCharacters(in: .whitespacesAndNewlines)
        var updated = bot
        updated.name = trimmedName
        updated.summary = trimmedSummary.isEmpty ? nil : trimmedSummary
        updated.isOnboarding = false
        state.updateBot(updated)
        savedHint = "已保存"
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
