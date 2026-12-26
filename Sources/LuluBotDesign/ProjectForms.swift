import LuluBotClient
import LuluBotCore
import SwiftUI
/// 新建项目表单（共享）：名称、可选目录与 Lead 选择，Lead 候选与默认项取自镜像
public struct ProjectCreateForm: View {
    let session: EngineSession
    let onSubmit: (String, String?, String?) async -> Bool
    let onCancel: () -> Void
    @State private var name = ""
    @State private var dir = ""
    @State private var selectedLeadId: String?
    @State private var isSubmitting = false
    public init(session: EngineSession, onSubmit: @escaping (String, String?, String?) async -> Bool, onCancel: @escaping () -> Void) {
        self.session = session; self.onSubmit = onSubmit; self.onCancel = onCancel
        _selectedLeadId = State(initialValue: session.mirror.defaultProjectLeadId)
    }
    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    public var body: some View {
        let candidates = session.mirror.projectLeadCandidates
        VStack(alignment: .leading, spacing: DS.Spacing.xxl) {
            field(L("项目名称", "Project Name")) {
                TextField(L("项目名称", "Project Name"), text: $name).textFieldStyle(.roundedBorder).onSubmit { submit() }
            }
            field(L("项目目录（可选）", "Directory (Optional)")) {
                TextField(L("如 ~/Workspaces/project", "e.g. ~/Workspaces/project"), text: $dir).textFieldStyle(.roundedBorder)
                Text(L("仅作为项目目录引用，不会写入或删除其中的文件。", "Referenced only; files inside are never written or deleted."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            field("Lead") {
                if candidates.isEmpty {
                    Text(L("没有可用的 Bot 作为 Lead", "No bots available as Lead")).font(.caption).foregroundStyle(.secondary)
                } else {
                    Picker("Lead", selection: $selectedLeadId) {
                        ForEach(candidates) { bot in Text(bot.name).tag(Optional(bot.id)) }
                    }.pickerStyle(.menu)
                }
            }
            HStack(spacing: DS.Spacing.md) {
                Spacer(minLength: 0)
                Button(L("取消", "Cancel")) { onCancel() }.disabled(isSubmitting)
                Button(L("创建", "Create")) { submit() }
                    .disabled(trimmedName.isEmpty || selectedLeadId == nil || isSubmitting)
            }
        }
        .padding(DS.Spacing.section)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    private func field<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            Text(title).font(DS.Typography.sectionHeader).foregroundStyle(.secondary)
            content()
        }
    }
    private func submit() {
        guard !trimmedName.isEmpty, let leadId = selectedLeadId, !isSubmitting else { return }
        isSubmitting = true
        let projectName = trimmedName, projectDir = dir
        Task { @MainActor in
            _ = await onSubmit(projectName, projectDir.isEmpty ? nil : projectDir, leadId)
            isSubmitting = false
        }
    }
}
