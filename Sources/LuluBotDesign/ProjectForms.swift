import LuluBotClient
import LuluBotCore
import SwiftUI
#if canImport(AppKit)
import AppKit
#endif

/// 新建项目表单（共享）：名称、目录与负责人选择，候选与默认项取自镜像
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
        .environment(\.remoteFiles, session.remoteFiles)
        .onChange(of: session.mirror.defaultProjectLeadId, initial: true) { _, defaultId in
            if selectedLeadId == nil {
                selectedLeadId = defaultId
            }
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
            nameSection
            directorySection
            leadSection
        }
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
    /// macOS：系统分组表单（与 iOS 同字段结构）+ 底部标准 bordered / borderedProminent 按钮
    private var macOSForm: some View {
        VStack(spacing: 0) {
            Form {
                nameSection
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

    private var nameSection: some View {
        Section {
            TextField(L("名称", "Name"), text: $name, prompt: promptText(L("名称", "Name")))
                .labelsHidden()
                #if os(iOS)
                .submitLabel(.done)
                #endif
                .onSubmit { submit() }
        } header: {
            Text(L("名称", "Name"))
        }
    }

    private var directorySection: some View {
        Section {
            TextField(
                L("目录", "Directory"),
                text: $dir,
                prompt: promptText(L("如 ~/Documents/LuluBot/my-project", "e.g. ~/Documents/LuluBot/my-project"))
            )
            .labelsHidden()
            #if os(iOS)
            .textInputAutocapitalization(.never)
            #endif
            .autocorrectionDisabled()
            .onSubmit { submit() }
        } header: {
            Text(L("目录", "Directory"))
        } footer: {
            Text(L("默认目录不存在时会自动创建；归档不会删除其中的文件。", "Default directory is created automatically; archiving never deletes files inside."))
        }
    }

    /// macOS 分组表单里无边框 TextField 未聚焦时默认 placeholder 颜色过深，显式采用系统 `.tertiary` 与聚焦态和 iOS 对齐
    private func promptText(_ value: String) -> Text {
        #if os(macOS)
        Text(value).foregroundStyle(.tertiary)
        #else
        Text(value)
        #endif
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
                            BotAvatar(bot: selected, size: DS.Avatar.sm)
                            Text(selected.name)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                #else
                LabeledContent(L("负责人", "Lead")) {
                    ProjectLeadPopUpButton(
                        candidates: candidates,
                        selectedLeadId: $selectedLeadId,
                        remoteFiles: session.remoteFiles
                    )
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

#if canImport(AppKit)
/// macOS 负责人下拉选择器：原生 `NSPopUpButton` 复用 `MenuIcon.botAvatar` 展示当前与候选 Bot 头像
private struct ProjectLeadPopUpButton: View {
    let candidates: [Bot]
    @Binding var selectedLeadId: String?
    let remoteFiles: RemoteFiles
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        // 读取 revision 建立远程头像下载完成后的刷新依赖
        let revision = remoteFiles.revision
        ProjectLeadPopUpRepresentable(
            candidates: candidates,
            selectedLeadId: $selectedLeadId,
            remoteFiles: remoteFiles,
            colorScheme: colorScheme,
            remoteFilesRevision: revision
        )
        .fixedSize()
    }
}

/// 负责人下拉菜单填充逻辑（独立暴露便于单测核验头像与选中项）
@MainActor
public enum ProjectLeadPopUpMenu {
    /// 按候选列表生成下拉签名（候选资料、选中项、明暗外观与远程文件版本任一变化即重建）
    public static func signature(
        candidates: [Bot],
        selectedLeadId: String?,
        isDark: Bool,
        remoteFilesRevision: Int
    ) -> String {
        let items = candidates.map { "\($0.id)=\($0.name)#\($0.avatar ?? "")" }.joined(separator: "|")
        return "\(items)#\(selectedLeadId ?? "")#\(isDark ? "d" : "l")#\(remoteFilesRevision)"
    }

    /// 填充原生 `NSPopUpButton` 的菜单项（含 Bot 原色头像与 macOS 27 图片可见性标记）并同步选中项
    public static func populate(
        _ button: NSPopUpButton,
        candidates: [Bot],
        selectedLeadId: String?,
        remoteFiles: RemoteFiles?
    ) {
        button.removeAllItems()
        for bot in candidates {
            let item = NSMenuItem(title: bot.name, action: nil, keyEquivalent: "")
            item.representedObject = bot.id
            item.image = MenuIcon.botAvatar(bot, isLead: false).nsImage(remoteFiles: remoteFiles)
            // macOS 27 起菜单图片默认隐藏，负责人下拉选项头像须始终显示
            if #available(macOS 27.0, *) {
                item.preferredImageVisibility = .visible
            }
            button.menu?.addItem(item)
        }
        if let selectedLeadId,
           let index = button.itemArray.firstIndex(where: { ($0.representedObject as? String) == selectedLeadId }) {
            button.selectItem(at: index)
        } else if !candidates.isEmpty {
            button.selectItem(at: 0)
        }
    }
}

private struct ProjectLeadPopUpRepresentable: NSViewRepresentable {
    let candidates: [Bot]
    @Binding var selectedLeadId: String?
    let remoteFiles: RemoteFiles
    let colorScheme: ColorScheme
    let remoteFilesRevision: Int

    @MainActor
    final class Coordinator: NSObject {
        var onSelect: (String) -> Void = { _ in }
        var signature = ""

        @objc func picked(_ sender: NSPopUpButton) {
            guard let id = sender.selectedItem?.representedObject as? String else { return }
            onSelect(id)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSPopUpButton {
        let button = NSPopUpButton(frame: .zero, pullsDown: false)
        button.isBordered = false
        button.controlSize = .regular
        button.font = .systemFont(ofSize: NSFont.systemFontSize)
        button.imagePosition = .imageLeading
        button.target = context.coordinator
        button.action = #selector(Coordinator.picked(_:))
        updateNSView(button, context: context)
        return button
    }

    func updateNSView(_ button: NSPopUpButton, context: Context) {
        let coordinator = context.coordinator
        coordinator.onSelect = { id in
            selectedLeadId = id
        }
        let signature = ProjectLeadPopUpMenu.signature(
            candidates: candidates,
            selectedLeadId: selectedLeadId,
            isDark: colorScheme == .dark,
            remoteFilesRevision: remoteFilesRevision
        )
        guard signature != coordinator.signature else { return }
        coordinator.signature = signature
        ProjectLeadPopUpMenu.populate(
            button,
            candidates: candidates,
            selectedLeadId: selectedLeadId,
            remoteFiles: remoteFiles
        )
    }
}
#endif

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
                    HStack(spacing: DS.Spacing.sm) {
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
