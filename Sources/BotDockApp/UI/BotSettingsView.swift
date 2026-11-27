import AppKit
import BotDockCore
import SwiftUI

/// 独立 Bot 设置窗口控制器（参考 Apple Messages 联系人信息面板，从聊天面板点击 Bot 头像进入）
@MainActor
final class BotSettingsWindowController {
    private var window: NSWindow?
    private var hosting: NSHostingController<BotSettingsView>?

    func show(botId: String, state: AppState, onStartChat: @escaping (Bot) -> Void) {
        let rootView = BotSettingsView(
            botId: botId,
            state: state,
            onStartChat: onStartChat,
            onDeleted: { [weak self] in self?.window?.close() }
        )

        if let window, let hosting {
            hosting.rootView = rootView
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
            return
        }

        let controller = NSHostingController(rootView: rootView)
        let window = NSWindow(contentViewController: controller)
        window.title = "Bot 信息"
        window.level = .floating
        window.styleMask = [.titled, .closable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 420, height: 540))
        window.center()
        self.hosting = controller
        self.window = window

        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }
}

/// 独立 Bot 设置面板（参考 Apple Messages 联系人详情页：顶部居中头像 + 快捷动作胶囊 + 分组表单）
struct BotSettingsView: View {
    let botId: String
    @Bindable var state: AppState
    let onStartChat: (Bot) -> Void
    let onDeleted: () -> Void

    @State private var nameInput: String = ""
    @State private var summaryInput: String = ""
    @State private var showDeleteConfirm: Bool = false
    @State private var savedHint: String?

    private var bot: Bot? {
        state.bots.first { $0.id == botId }
    }

    var body: some View {
        Group {
            if let bot {
                content(for: bot)
            } else {
                ContentUnavailableView("Bot 不存在", systemImage: "person.slash")
            }
        }
        .frame(width: 420, height: 540)
        .task(id: botId) {
            syncFields()
            await state.refreshBotStates()
        }
    }

    private func content(for bot: Bot) -> some View {
        VStack(spacing: 0) {
            // 顶部居中头像 + 名称 + 快捷动作（Apple Messages 联系人详情风格）
            VStack(spacing: 10) {
                BotAvatar(bot: bot, size: 64)
                    .shadow(color: .black.opacity(0.12), radius: 8, y: 3)

                VStack(spacing: 3) {
                    Text(bot.name)
                        .font(.title2.weight(.semibold))
                    HStack(spacing: 6) {
                        Circle()
                            .fill((state.botStates[bot.id] ?? .offline).color)
                            .frame(width: 7, height: 7)
                        Text(bot.summary ?? (bot.isOnboarding ? "正在对话引导创建…" : "\(bot.engine.displayName) · \((state.botStates[bot.id] ?? .offline).title)"))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                // 快捷动作按钮组（参考 Apple Messages 顶部圆角操作卡片）
                HStack(spacing: 10) {
                    quickActionButton(title: "发消息", systemImage: "bubble.left.fill", tint: .accentColor) {
                        onStartChat(bot)
                    }
                    quickActionButton(title: "终端", systemImage: "terminal.fill", tint: .secondary) {
                        state.openAttachInTerminal(for: bot)
                    }
                    quickActionButton(title: "目录", systemImage: "folder.fill", tint: .secondary) {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: bot.workspacePath)])
                    }
                    quickActionButton(title: "删除", systemImage: "trash.fill", tint: .red) {
                        showDeleteConfirm = true
                    }
                }
                .padding(.top, 4)
            }
            .padding(.top, 26)
            .padding(.bottom, 14)
            .padding(.horizontal, 20)

            Form {
                Section("基本设定") {
                    TextField("名称", text: $nameInput)
                    TextField("职责简介", text: $summaryInput, prompt: Text("一句话说明这个 Bot 擅长做什么"))
                    HStack {
                        if let savedHint {
                            Text(savedHint)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("保存修改") {
                            saveProfile(for: bot)
                        }
                        .disabled(nameInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }

                Section("工作区与运行时") {
                    LabeledContent("Agent 引擎", value: bot.engine.displayName)
                    LabeledContent("运行状态", value: (state.botStates[bot.id] ?? .offline).title)
                    LabeledContent("记忆空间", value: bot.memoryNamespace)
                    LabeledContent("会话名", value: bot.herdrSessionName)
                    LabeledContent("项目目录") {
                        Text(bot.workspacePath)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(bot.workspacePath)
                    }
                }

                if !state.sharedSkills.isEmpty {
                    Section("项目级共享 Skills（软链）") {
                        ForEach(state.sharedSkills, id: \.self) { skill in
                            Toggle(skill, isOn: skillBinding(skill, for: bot))
                        }
                    }
                }
            }
            .formStyle(.grouped)
        }
        .confirmationDialog("删除 Bot「\(bot.name)」？", isPresented: $showDeleteConfirm) {
            Button("删除", role: .destructive) {
                state.deleteBot(bot)
                onDeleted()
            }
        } message: {
            Text("只移除 BotDock 中的记录，项目工作目录仍保留在磁盘上。")
        }
    }

    private func quickActionButton(
        title: String,
        systemImage: String,
        tint: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(tint)
                Text(title)
                    .font(.caption2)
                    .foregroundStyle(tint == .red ? .red : .primary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 12))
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
        savedHint = "已保存并同步到项目目录"
    }

    private func skillBinding(_ skill: String, for bot: Bot) -> Binding<Bool> {
        Binding(
            get: { bot.enabledSkills.contains(skill) },
            set: { enabled in
                var updated = bot
                if enabled {
                    if !updated.enabledSkills.contains(skill) {
                        updated.enabledSkills.append(skill)
                    }
                } else {
                    updated.enabledSkills.removeAll { $0 == skill }
                }
                state.updateBot(updated)
            }
        )
    }
}
