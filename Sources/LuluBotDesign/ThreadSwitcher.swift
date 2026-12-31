import LuluBotClient
import LuluBotCore
import SwiftUI

/// 话题切换菜单构造（Mac 原生菜单与共享渲染器共用）
@MainActor
public enum ThreadSwitcherMenu {
    /// 生成话题切换菜单：全部开放话题、新建话题，以及当前话题的重命名 / 关闭入口
    public static func model(
        items: [ThreadSwitchItem],
        currentThreadId: String?,
        onSelect: @escaping (BotThread) -> Void,
        onNewThread: @escaping () -> Void,
        onRenameCurrent: (() -> Void)? = nil,
        onCloseCurrent: (() -> Void)? = nil
    ) -> MenuModel {
        var elements: [MenuElement] = items.map { item in
            let subtitle: String? = if item.thread.isDefault {
                L("主会话", "Main Session")
            } else if item.unreadCount > 0 {
                L("\(item.unreadCount) 条未读", "\(item.unreadCount) unread")
            } else {
                nil
            }
            return .action(
                title: item.thread.title,
                subtitle: subtitle,
                icon: .systemImage("bubble.left"),
                isChecked: item.thread.id == currentThreadId
            ) {
                onSelect(item.thread)
            }
        }
        elements.append(.separator)
        elements.append(.action(
            title: L("新建会话", "New Session"),
            icon: .systemImage("plus.bubble")
        ) {
            onNewThread()
        })
        let current = items.first { $0.thread.id == currentThreadId }?.thread
        if let onRenameCurrent, let current, !current.isDefault {
            elements.append(.action(title: L("重命名", "Rename"), icon: .systemImage("pencil")) {
                onRenameCurrent()
            })
        }
        if let onCloseCurrent, let current, !current.isDefault {
            elements.append(.separator)
            elements.append(.action(
                title: L("关闭会话", "Close Session"),
                icon: .systemImage("xmark.circle"),
                role: .destructive
            ) {
                onCloseCurrent()
            })
        }
        return MenuModel(title: L("会话", "Sessions"), elements: elements)
    }
}

/// 话题切换列表分组（可带自定义成员头与空态）
@MainActor
public struct ThreadSwitcherGroup: Identifiable {
    public let id: String
    let header: AnyView?
    let items: [ThreadSwitchItem]
    let emptyText: String?

    public init(id: String = "default", items: [ThreadSwitchItem], emptyText: String? = nil) {
        self.id = id
        self.header = nil
        self.items = items
        self.emptyText = emptyText
    }

    public init<Header: View>(
        id: String,
        items: [ThreadSwitchItem],
        emptyText: String? = nil,
        @ViewBuilder header: () -> Header
    ) {
        self.id = id
        self.header = AnyView(header())
        self.items = items
        self.emptyText = emptyText
    }
}

/// 话题切换列表（Mac 浮层与 iOS 弹层共用）：按分组切换、长按 / 右键重命名与关闭
public struct ThreadSwitcherList: View {
    let groups: [ThreadSwitcherGroup]
    let currentThreadId: String?
    let allowsEditing: Bool
    let onSelect: (BotThread) -> Void
    let onRename: (BotThread, String) -> Void
    let onClose: (BotThread) -> Void

    @State private var renameTarget: BotThread?
    @State private var renameText = ""

    public init(
        items: [ThreadSwitchItem],
        currentThreadId: String?,
        onSelect: @escaping (BotThread) -> Void,
        onRename: @escaping (BotThread, String) -> Void,
        onClose: @escaping (BotThread) -> Void
    ) {
        self.init(
            groups: [ThreadSwitcherGroup(items: items)],
            currentThreadId: currentThreadId,
            onSelect: onSelect,
            onRename: onRename,
            onClose: onClose
        )
    }

    public init(
        groups: [ThreadSwitcherGroup],
        currentThreadId: String?,
        allowsEditing: Bool = true,
        onSelect: @escaping (BotThread) -> Void,
        onRename: @escaping (BotThread, String) -> Void,
        onClose: @escaping (BotThread) -> Void
    ) {
        self.groups = groups
        self.currentThreadId = currentThreadId
        self.allowsEditing = allowsEditing
        self.onSelect = onSelect
        self.onRename = onRename
        self.onClose = onClose
    }

    public var body: some View {
        List {
            ForEach(groups) { group in
                Section {
                    if group.items.isEmpty, let emptyText = group.emptyText {
                        Text(emptyText)
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                    ForEach(group.items) { item in
                        Button {
                            onSelect(item.thread)
                        } label: {
                            row(for: item)
                        }
                        .buttonStyle(.plain)
                        .nativeContextActions { contextMenu(for: item) }
                        #if os(iOS)
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            if allowsEditing && !item.thread.isDefault {
                                Button(L("关闭", "Close")) {
                                    onClose(item.thread)
                                }
                                .tint(DS.SwipeAction.neutral)
                            }
                        }
                        #endif
                    }
                } header: {
                    if let header = group.header {
                        header.textCase(nil)
                    }
                }
            }
        }
        #if os(iOS)
        .listStyle(.insetGrouped)
        #else
        .listStyle(.inset)
        #endif
        .alert(L("重命名会话", "Rename Session"), isPresented: Binding(
            get: { renameTarget != nil },
            set: { if !$0 { renameTarget = nil } }
        )) {
            TextField(L("会话名称", "Session Name"), text: $renameText)
            Button(L("取消", "Cancel"), role: .cancel) { renameTarget = nil }
            Button(L("确定", "OK")) {
                if let target = renameTarget {
                    onRename(target, renameText)
                }
                renameTarget = nil
            }
        }
    }

    /// 长按/右键菜单：可编辑且非默认话题提供重命名与关闭（按编辑 / 危险操作分段）
    private func contextMenu(for item: ThreadSwitchItem) -> MenuModel {
        guard allowsEditing, !item.thread.isDefault else { return MenuModel(elements: []) }
        return MenuModel.sectioned([
            [
                .action(title: L("重命名", "Rename"), icon: .systemImage("pencil")) {
                    renameText = item.thread.title
                    renameTarget = item.thread
                },
            ],
            [
                .action(title: L("关闭会话", "Close Session"), icon: .systemImage("xmark.circle"), role: .destructive) {
                    onClose(item.thread)
                },
            ],
        ])
    }

    private func row(for item: ThreadSwitchItem) -> some View {
        HStack(spacing: DS.Spacing.md) {
            Circle()
                .fill(item.isBusy ? AnyShapeStyle(DS.StatusColor.working) : AnyShapeStyle(Color.secondary))
                .frame(width: DS.Bubble.typingDotSize, height: DS.Bubble.typingDotSize)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                Text(item.thread.title)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if item.thread.isDefault {
                    Text(L("主会话", "Main Session"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: DS.Spacing.md)
            if item.unreadCount > 0 {
                Text("\(item.unreadCount)")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(BrandTheme.accent)
            }
            if item.thread.id == currentThreadId {
                Image(systemName: "checkmark")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(BrandTheme.accent)
            }
        }
        .contentShape(Rectangle())
    }
}

/// 自更新的话题切换弹层（iOS 顶栏标题点击弹出）：监听镜像变化自动刷新话题列表
public struct ThreadSwitcherSheet: View {
    let mirror: EngineMirror
    let bot: Bot
    let currentThreadId: String?
    let onSelect: (BotThread) -> Void
    let onNewThread: () -> Void
    let onRename: (BotThread, String) -> Void
    let onClose: (BotThread) -> Void
    @Environment(\.dismiss) private var dismiss

    public init(
        mirror: EngineMirror,
        bot: Bot,
        currentThreadId: String?,
        onSelect: @escaping (BotThread) -> Void,
        onNewThread: @escaping () -> Void,
        onRename: @escaping (BotThread, String) -> Void,
        onClose: @escaping (BotThread) -> Void
    ) {
        self.mirror = mirror
        self.bot = bot
        self.currentThreadId = currentThreadId
        self.onSelect = onSelect
        self.onNewThread = onNewThread
        self.onRename = onRename
        self.onClose = onClose
    }

    public var body: some View {
        NavigationStack {
            ThreadSwitcherList(
                items: mirror.switchItems(for: bot),
                currentThreadId: currentThreadId,
                onSelect: onSelect,
                onRename: onRename,
                onClose: onClose
            )
            .navigationTitle(L("会话", "Sessions"))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(action: onNewThread) {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel(L("新会话", "New Session"))
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(role: .close) { dismiss() }
                }
            }
            #endif
        }
    }
}
