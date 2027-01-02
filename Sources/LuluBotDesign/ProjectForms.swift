import LuluBotClient
import LuluBotCore
import SwiftUI
#if canImport(AppKit)
import AppKit
#endif

/// 新建项目表单（共享）：名称、目录与负责人选择（已有 Bot 或新建项目角色），候选与默认项取自镜像
public struct ProjectCreateForm: View {
    let session: EngineSession
    /// 提交：名称、目录、已有负责人 id、新建负责人（后两者二选一）
    let onSubmit: (String, String?, String?, NewProjectLead?) async -> Bool
    let onCancel: () -> Void
    @State private var name = ""
    @State private var dir = ""
    @State private var leadChoice: ProjectLeadChoice?
    @State private var newLead = NewProjectLeadDraft()
    @State private var isSubmitting = false

    public init(
        session: EngineSession,
        onSubmit: @escaping (String, String?, String?, NewProjectLead?) async -> Bool,
        onCancel: @escaping () -> Void
    ) {
        self.session = session
        self.onSubmit = onSubmit
        self.onCancel = onCancel
        _leadChoice = State(initialValue: session.mirror.defaultProjectLeadId.map { .existing($0) })
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var isLeadReady: Bool {
        switch leadChoice {
        case .existing: true
        case .new: newLead.canSubmit(existingBots: session.mirror.bots)
        case nil: false
        }
    }

    private var canSubmit: Bool {
        !trimmedName.isEmpty && isLeadReady && !isSubmitting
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
            if leadChoice == nil {
                leadChoice = defaultId.map { .existing($0) }
            }
        }
        .onChange(of: leadChoice) { _, choice in
            if choice == .new, newLead.base == nil {
                newLead.base = session.mirror.defaultNewLeadBase
            }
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
    /// macOS：系统分组表单（与 iOS 同字段结构）+ 底部标准 bordered / 品牌主按钮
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
                    .brandProminentButtonStyle()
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
                prompt: promptText(L("留空则使用 ~/Documents/LuluBot/<项目名>", "Leave blank to use ~/Documents/LuluBot/<project name>"))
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
            #if os(iOS)
            NavigationLink {
                ProjectLeadPicker(leadChoice: $leadChoice, candidates: candidates)
            } label: {
                HStack(spacing: DS.Spacing.sm) {
                    Text(L("负责人", "Lead"))
                    Spacer(minLength: DS.Spacing.sm)
                    if case .existing(let id) = leadChoice, let selected = candidates.first(where: { $0.id == id }) {
                        BotAvatar(bot: selected, size: DS.Avatar.sm)
                        Text(selected.name)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else if leadChoice == .new {
                        Image(systemName: ProjectLeadText.newLeadSymbol)
                            .frame(width: DS.Avatar.sm)
                            .foregroundStyle(.secondary)
                        Text(ProjectLeadText.newLead)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            #else
            LabeledContent(L("负责人", "Lead")) {
                ProjectLeadPopUpButton(
                    candidates: candidates,
                    leadChoice: $leadChoice,
                    remoteFiles: session.remoteFiles
                )
            }
            #endif
            if leadChoice == .new {
                newLeadFields
            }
        } footer: {
            leadFooter
        }
    }

    /// 选中「新建负责人」后展开：名称与「基于」（「新建 Bot」按 Agent 在前作为默认项，「复制现有 Bot」在后）
    @ViewBuilder
    private var newLeadFields: some View {
        LabeledContent {
            TextField(L("名称", "Name"), text: $newLead.name, prompt: promptText(L("必填", "Required")))
                .multilineTextAlignment(.trailing)
                .labelsHidden()
                .onSubmit { submit() }
        } label: {
            Text(L("名称", "Name"))
        }
        Picker(L("基于", "Based on"), selection: $newLead.base) {
            Section(L("新建 Bot", "New Bot")) {
                ForEach(session.mirror.creatableAgents) { agent in
                    Text(agent.name)
                        .tag(NewProjectLeadDraft.Base?.some(.blank(agentId: agent.id)))
                }
            }
            Section(L("复制现有 Bot", "Copy from Bot")) {
                ForEach(session.mirror.newLeadTemplates) { bot in
                    Text(bot.name).tag(NewProjectLeadDraft.Base?.some(.template(botId: bot.id)))
                }
            }
        }
    }

    /// 负责人分组脚注：仅选中「新建负责人」且名称与已有 Bot 重名时给出校验提示
    @ViewBuilder
    private var leadFooter: some View {
        if leadChoice == .new, newLead.isDuplicate(in: session.mirror.bots) {
            Text(L("已存在同名 Bot", "A bot with this name already exists"))
                .foregroundStyle(DS.StatusColor.error)
        }
    }

    private func submit() {
        guard canSubmit else { return }
        isSubmitting = true
        let projectName = trimmedName, projectDir = dir.trimmingCharacters(in: .whitespacesAndNewlines)
        let leadId: String?, lead: NewProjectLead?
        switch leadChoice {
        case .existing(let id): (leadId, lead) = (id, nil)
        default: (leadId, lead) = (nil, newLead.request)
        }
        Task { @MainActor in
            _ = await onSubmit(projectName, projectDir.isEmpty ? nil : projectDir, leadId, lead)
            isSubmitting = false
        }
    }
}

/// 负责人选择器里「新建负责人」项的文案与图标（Mac 下拉与 iOS 列表共用；菜单项按规范不加省略号）
private enum ProjectLeadText {
    static var newLead: String { L("新建负责人", "New Lead") }
    /// 「新建负责人」项的 SF Symbol，占 Bot 头像位
    static let newLeadSymbol = "person.badge.plus"
}

#if canImport(AppKit)
/// macOS 负责人下拉选择器：原生 `NSPopUpButton` 复用 `MenuIcon.botAvatar` 展示当前与候选 Bot 头像
private struct ProjectLeadPopUpButton: View {
    let candidates: [Bot]
    @Binding var leadChoice: ProjectLeadChoice?
    let remoteFiles: RemoteFiles
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        // 读取 revision 建立远程头像下载完成后的刷新依赖
        let revision = remoteFiles.revision
        ProjectLeadPopUpRepresentable(
            candidates: candidates,
            leadChoice: $leadChoice,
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
        leadChoice: ProjectLeadChoice?,
        isDark: Bool,
        remoteFilesRevision: Int
    ) -> String {
        let items = candidates.map { "\($0.id)=\($0.name)#\($0.avatar ?? "")" }.joined(separator: "|")
        return "\(items)#\(String(describing: leadChoice))#\(isDark ? "d" : "l")#\(remoteFilesRevision)"
    }

    /// 填充原生 `NSPopUpButton` 的菜单项（含 Bot 原色头像与 macOS 27 图片可见性标记），末尾分隔线后接「新建负责人」，并同步选中项
    public static func populate(
        _ button: NSPopUpButton,
        candidates: [Bot],
        leadChoice: ProjectLeadChoice?,
        remoteFiles: RemoteFiles?
    ) {
        button.removeAllItems()
        for bot in candidates {
            let item = NSMenuItem(title: bot.name, action: nil, keyEquivalent: "")
            item.representedObject = ProjectLeadChoice.existing(bot.id)
            item.image = MenuIcon.botAvatar(bot, isLead: false).nsImage(remoteFiles: remoteFiles)
            item.alwaysShowImage()
            button.menu?.addItem(item)
        }
        if !candidates.isEmpty {
            button.menu?.addItem(.separator())
        }
        let newItem = NSMenuItem(title: ProjectLeadText.newLead, action: nil, keyEquivalent: "")
        newItem.representedObject = ProjectLeadChoice.new
        newItem.image = NSImage(systemSymbolName: ProjectLeadText.newLeadSymbol, accessibilityDescription: nil)
        newItem.alwaysShowImage()
        button.menu?.addItem(newItem)
        if let leadChoice,
           let index = button.itemArray.firstIndex(where: { ($0.representedObject as? ProjectLeadChoice) == leadChoice }) {
            button.selectItem(at: index)
        } else if !candidates.isEmpty {
            button.selectItem(at: 0)
        }
    }
}

private struct ProjectLeadPopUpRepresentable: NSViewRepresentable {
    let candidates: [Bot]
    @Binding var leadChoice: ProjectLeadChoice?
    let remoteFiles: RemoteFiles
    let colorScheme: ColorScheme
    let remoteFilesRevision: Int

    @MainActor
    final class Coordinator: NSObject {
        var onSelect: (ProjectLeadChoice) -> Void = { _ in }
        var signature = ""

        @objc func picked(_ sender: NSPopUpButton) {
            guard let choice = sender.selectedItem?.representedObject as? ProjectLeadChoice else { return }
            onSelect(choice)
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
        coordinator.onSelect = { choice in
            leadChoice = choice
        }
        let signature = ProjectLeadPopUpMenu.signature(
            candidates: candidates,
            leadChoice: leadChoice,
            isDark: colorScheme == .dark,
            remoteFilesRevision: remoteFilesRevision
        )
        guard signature != coordinator.signature else { return }
        coordinator.signature = signature
        ProjectLeadPopUpMenu.populate(
            button,
            candidates: candidates,
            leadChoice: leadChoice,
            remoteFiles: remoteFiles
        )
    }
}
#endif

#if os(iOS)
/// iOS Lead 选择页：标准分组列表，行带头像与当前选中勾选，末尾单独一组「新建负责人」
private struct ProjectLeadPicker: View {
    @Binding var leadChoice: ProjectLeadChoice?
    let candidates: [Bot]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            Section {
                ForEach(candidates) { bot in
                    row(choice: .existing(bot.id)) {
                        BotAvatar(bot: bot, size: DS.Avatar.sm)
                        Text(bot.name)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                    }
                }
            }
            Section {
                row(choice: .new) {
                    Image(systemName: ProjectLeadText.newLeadSymbol)
                        .frame(width: DS.Avatar.sm)
                    Text(ProjectLeadText.newLead)
                        .foregroundStyle(.primary)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(L("负责人", "Lead"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private func row<Label: View>(choice: ProjectLeadChoice, @ViewBuilder label: () -> Label) -> some View {
        Button {
            leadChoice = choice
            dismiss()
        } label: {
            HStack(spacing: DS.Spacing.sm) {
                label()
                Spacer(minLength: DS.Spacing.sm)
                if choice == leadChoice {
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
#endif
