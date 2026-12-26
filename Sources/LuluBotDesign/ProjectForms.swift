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
        self.session = session
        self.onSubmit = onSubmit
        self.onCancel = onCancel
        _selectedLeadId = State(initialValue: session.mirror.defaultProjectLeadId)
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var canSubmit: Bool { !trimmedName.isEmpty && selectedLeadId != nil && !isSubmitting }

    public var body: some View {
        #if os(iOS)
        iOSForm
        #else
        macOSForm
        #endif
    }

    #if os(iOS)
    /// iOS：原生分组表单，取消 / 创建按钮放在顶部导航栏
    private var iOSForm: some View {
        Form {
            Section {
                TextField(L("项目名称", "Project Name"), text: $name)
                    .submitLabel(.done)
                    .onSubmit { submit() }
            } header: {
                Text(L("项目名称", "Project Name"))
            }
            directorySection
            leadSection
        }
        .environment(\.remoteFiles, session.remoteFiles)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(L("取消", "Cancel")) { onCancel() }
                    .tint(.primary)
                    .disabled(isSubmitting)
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(L("创建", "Create")) { submit() }
                    .disabled(!canSubmit)
            }
        }
        .interactiveDismissDisabled(isSubmitting)
    }
    #else
    /// macOS：系统分组表单 + 底部标准 bordered / borderedProminent 按钮
    private var macOSForm: some View {
        VStack(spacing: 0) {
            Form {
                Section(L("项目名称", "Project Name")) {
                    TextField(L("项目名称", "Project Name"), text: $name)
                        .onSubmit { submit() }
                }
                directorySection
                leadSection
            }
            .formStyle(.grouped)
            Divider()
            HStack(spacing: DS.Spacing.sm) {
                Spacer(minLength: 0)
                Button(L("取消", "Cancel")) { onCancel() }
                    .buttonStyle(.bordered)
                    .keyboardShortcut(.cancelAction)
                    .disabled(isSubmitting)
                Button(L("创建", "Create")) { submit() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSubmit)
            }
            .padding(DS.Spacing.lg)
        }
    }
    #endif

    private var directorySection: some View {
        Section {
            TextField(L("如 ~/Workspaces/project", "e.g. ~/Workspaces/project"), text: $dir)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .autocorrectionDisabled()
        } header: {
            Text(L("项目目录（可选）", "Directory (Optional)"))
        } footer: {
            Text(L("仅作为项目目录引用，不会写入或删除其中的文件。", "Referenced only; files inside are never written or deleted."))
        }
    }

    @ViewBuilder
    private var leadSection: some View {
        let candidates = session.mirror.projectLeadCandidates
        Section {
            if candidates.isEmpty {
                Text(L("没有可用的 Bot 作为 Lead", "No bots available as Lead"))
                    .foregroundStyle(.secondary)
            } else {
                #if os(iOS)
                NavigationLink {
                    ProjectLeadPicker(selectedLeadId: $selectedLeadId, candidates: candidates)
                } label: {
                    HStack(spacing: DS.Spacing.sm) {
                        Text("Lead")
                        Spacer(minLength: DS.Spacing.sm)
                        if let selected = candidates.first(where: { $0.id == selectedLeadId }) {
                            BotAvatar(bot: selected, size: DS.Avatar.xs)
                            Text(selected.name)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                #else
                Picker("Lead", selection: $selectedLeadId) {
                    ForEach(candidates) { bot in
                        Text(bot.name).tag(Optional(bot.id))
                    }
                }
                #endif
            }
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

#if os(iOS)
/// iOS Lead 选择页：标准分组列表，行带头像与当前选中勾选
private struct ProjectLeadPicker: View {
    @Binding var selectedLeadId: String?
    let candidates: [Bot]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            ForEach(candidates) { bot in
                Button {
                    selectedLeadId = bot.id
                    dismiss()
                } label: {
                    HStack(spacing: DS.Spacing.md) {
                        BotAvatar(bot: bot, size: DS.Avatar.sm)
                        Text(bot.name)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Spacer(minLength: DS.Spacing.sm)
                        if bot.id == selectedLeadId {
                            Image(systemName: "checkmark")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(BrandTheme.accent)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Lead")
        .navigationBarTitleDisplayMode(.inline)
    }
}
#endif
