import LuluBotClient
import LuluBotCore
import SwiftUI

/// 新建项目表单（共享）：名称、目录与 Lead 选择，Lead 候选与默认项取自镜像
public struct ProjectCreateForm: View {
    let session: EngineSession
    let onSubmit: (String, String?, String?) async -> Bool
    let onCancel: () -> Void
    @State private var name = ""
    @State private var dir = ""
    /// 最近一次按名称自动填充的目录，用于区分用户手动修改
    @State private var lastAutoDir = ""
    @State private var selectedLeadId: String?
    @State private var isSubmitting = false

    public init(session: EngineSession, onSubmit: @escaping (String, String?, String?) async -> Bool, onCancel: @escaping () -> Void) {
        self.session = session
        self.onSubmit = onSubmit
        self.onCancel = onCancel
        _selectedLeadId = State(initialValue: session.mirror.defaultProjectLeadId)
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var trimmedDir: String { dir.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var canSubmit: Bool {
        !trimmedName.isEmpty && !trimmedDir.isEmpty && selectedLeadId != nil && !isSubmitting
    }

    public var body: some View {
        Group {
            #if os(iOS)
            iOSForm
            #else
            macOSForm
            #endif
        }
        .onChange(of: name) { _, newName in
            guard dir.isEmpty || dir == lastAutoDir else { return }
            let autoDir = Project.defaultDirectory(forName: newName)
            dir = autoDir
            lastAutoDir = autoDir
        }
    }

    #if os(iOS)
    /// iOS：原生分组表单，取消 / 创建按钮放在顶部导航栏
    private var iOSForm: some View {
        Form {
            Section {
                TextField(L("名称", "Name"), text: $name)
                    .submitLabel(.done)
                    .onSubmit { submit() }
            } header: {
                Text(L("名称", "Name"))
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
                Section(L("名称", "Name")) {
                    TextField(L("名称", "Name"), text: $name)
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
            TextField(L("如 ~/Documents/LuluBot/my-project", "e.g. ~/Documents/LuluBot/my-project"), text: $dir)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .autocorrectionDisabled()
        } header: {
            Text(L("目录", "Directory"))
        } footer: {
            Text(L("默认目录不存在时会自动创建；归档不会删除其中的文件。", "Default directory is created automatically; archiving never deletes files inside."))
        }
    }

    @ViewBuilder
    private var leadSection: some View {
        let candidates = session.mirror.projectLeadCandidates
        Section {
            if candidates.isEmpty {
                Text(L("没有可用的 Bot 作为负责人", "No bots available as Lead"))
                    .foregroundStyle(.secondary)
            } else {
                #if os(iOS)
                NavigationLink {
                    ProjectLeadPicker(selectedLeadId: $selectedLeadId, candidates: candidates)
                } label: {
                    HStack(spacing: DS.Spacing.sm) {
                        Text(L("负责人", "Lead"))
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
                Picker(L("负责人", "Lead"), selection: $selectedLeadId) {
                    ForEach(candidates) { bot in
                        Text(bot.name).tag(Optional(bot.id))
                    }
                }
                #endif
            }
        }
    }

    private func submit() {
        guard !trimmedName.isEmpty, !trimmedDir.isEmpty, let leadId = selectedLeadId, !isSubmitting else { return }
        isSubmitting = true
        let projectName = trimmedName, projectDir = trimmedDir
        Task { @MainActor in
            _ = await onSubmit(projectName, projectDir, leadId)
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
        .navigationTitle(L("负责人", "Lead"))
        .navigationBarTitleDisplayMode(.inline)
    }
}
#endif
