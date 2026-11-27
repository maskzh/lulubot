import BotDockCore
import SwiftUI

/// 新建 Bot 表单：选择底层 Agent 引擎、工作目录与共享能力挂载
struct NewBotSheet: View {
    let state: AppState
    let onClose: () -> Void

    @State private var name: String = ""
    @State private var engine: AgentEngine = .claudeCode
    @State private var workspacePath: String = ""
    @State private var memoryNamespace: String = ""
    @State private var enableMemoryMCP: Bool = true
    @State private var errorText: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("新建 Bot")
                .font(.title3.weight(.semibold))

            Form {
                TextField("Bot 名称（如：私人助理 / 研发助手）", text: $name)

                Picker("底层 Agent 引擎", selection: $engine) {
                    ForEach(AgentEngine.allCases) { item in
                        Text(item.isFullAdapterReady ? item.displayName : "\(item.displayName)（骨架预留）")
                            .tag(item)
                    }
                }

                TextField("工作目录（留空自动在 ~/.botdock/bots/ 下创建）", text: $workspacePath)
                TextField("记忆 MCP 命名空间（留空默认按 Bot 名称隔离）", text: $memoryNamespace)
                Toggle("挂载共享记忆 MCP (ai-memory)", isOn: $enableMemoryMCP)
            }
            .formStyle(.grouped)

            if let errorText {
                Text(errorText)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button("取消") { onClose() }
                Button("创建") { saveBot() }
                    .buttonStyle(.borderedProminent)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(18)
        .frame(width: 460)
    }

    private func saveBot() {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return }

        let resolvedWorkspace = workspacePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? state.store.defaultWorkspaceURL(forBotName: trimmedName).path
            : workspacePath.trimmingCharacters(in: .whitespacesAndNewlines)

        let resolvedNamespace = memoryNamespace.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? nil
            : memoryNamespace.trimmingCharacters(in: .whitespacesAndNewlines)

        let enabledMCPs = enableMemoryMCP ? [BotStore.builtinMemoryMCPName] : []
        let bot = Bot(
            name: trimmedName,
            engine: engine,
            workspacePath: resolvedWorkspace,
            memoryNamespace: resolvedNamespace,
            enabledMCPs: enabledMCPs,
            enabledSkills: [BotStore.builtinInboxSkillName]
        )

        do {
            try state.createBot(bot)
            onClose()
        } catch {
            errorText = "创建失败：\(error.localizedDescription)"
        }
    }
}
