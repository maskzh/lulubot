import LuluBotClient
import LuluBotCore
import SwiftUI

/// 新建项目表单（共享）：名称、可选目录与 Lead 选择
public struct ProjectCreateForm: View {
    let leadCandidates: [Bot]
    let onSubmit: (String, String?, String?) async -> Project?
    let onCreated: (Project) -> Void
    let onCancel: () -> Void

    @State private var name: String
    @State private var dir = ""
    @State private var selectedLeadId: String?
    @State private var isSubmitting = false

    public init(
        leadCandidates: [Bot],
        defaultLeadId: String?,
        onSubmit: @escaping (String, String?, String?) async -> Project?,
        onCreated: @escaping (Project) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.leadCandidates = leadCandidates
        self.onSubmit = onSubmit
        self.onCreated = onCreated
        self.onCancel = onCancel
        _name = State(initialValue: "")
        _selectedLeadId = State(initialValue: defaultLeadId ?? leadCandidates.first?.id)
    }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canSubmit: Bool {
        !trimmedName.isEmpty && selectedLeadId != nil && !isSubmitting
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.xxl) {
            VStack(alignment: .leading, spacing: DS.Spacing.sm) {
                Text(L("项目名称", "Project Name"))
                    .font(DS.Typography.sectionHeader)
                    .foregroundStyle(.secondary)
                TextField(L("项目名称", "Project Name"), text: $name)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { submit() }
            }
            VStack(alignment: .leading, spacing: DS.Spacing.sm) {
                Text(L("项目目录（可选）", "Directory (Optional)"))
                    .font(DS.Typography.sectionHeader)
                    .foregroundStyle(.secondary)
                TextField(L("如 ~/Workspaces/project", "e.g. ~/Workspaces/project"), text: $dir)
                    .textFieldStyle(.roundedBorder)
                Text(L("仅作为项目目录引用，不会写入或删除其中的文件。", "Referenced only; files inside are never written or deleted."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: DS.Spacing.sm) {
                Text("Lead")
                    .font(DS.Typography.sectionHeader)
                    .foregroundStyle(.secondary)
                if leadCandidates.isEmpty {
                    Text(L("没有可用的 Bot 作为 Lead", "No bots available as Lead"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Picker("Lead", selection: $selectedLeadId) {
                        ForEach(leadCandidates) { bot in
                            Text(bot.name).tag(Optional(bot.id))
                        }
                    }
                    .pickerStyle(.menu)
                }
            }
            HStack(spacing: DS.Spacing.md) {
                Spacer(minLength: 0)
                Button(L("取消", "Cancel")) { onCancel() }
                    .disabled(isSubmitting)
                Button(L("创建", "Create")) { submit() }
                    .disabled(!canSubmit)
            }
        }
        .padding(DS.Spacing.section)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func submit() {
        guard canSubmit, let leadId = selectedLeadId else { return }
        let trimmedDir = dir.trimmingCharacters(in: .whitespacesAndNewlines)
        let dirValue = trimmedDir.isEmpty ? nil : trimmedDir
        let projectName = trimmedName
        isSubmitting = true
        Task { @MainActor in
            let created = await onSubmit(projectName, dirValue, leadId)
            isSubmitting = false
            if let created { onCreated(created) }
        }
    }
}
