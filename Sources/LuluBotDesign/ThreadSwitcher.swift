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
        canStartNewTopic: Bool,
        onSelect: @escaping (LuluBotCore.Thread) -> Void,
        onNewTopic: @escaping () -> Void,
        onRenameCurrent: (() -> Void)? = nil,
        onCloseCurrent: (() -> Void)? = nil
    ) -> MenuModel {
        var elements: [MenuElement] = items.map { item in
            let subtitle: String? = if item.thread.isDefault {
                L("默认话题", "Default Topic")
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
            title: L("新话题", "New Topic"),
            icon: .systemImage("plus.bubble"),
            isEnabled: canStartNewTopic
        ) {
            onNewTopic()
        })
        let current = items.first { $0.thread.id == currentThreadId }?.thread
        if let onRenameCurrent, let current {
            elements.append(.action(title: L("重命名话题…", "Rename Topic…"), icon: .systemImage("pencil")) {
                onRenameCurrent()
            })
        }
        if let onCloseCurrent, let current, !current.isDefault {
            elements.append(.separator)
            elements.append(.action(
                title: L("关闭话题", "Close Topic"),
                icon: .systemImage("xmark.circle"),
                role: .destructive
            ) {
                onCloseCurrent()
            })
        }
        return MenuModel(title: L("话题", "Topics"), elements: elements)
    }
}

/// 话题切换列表（iOS 弹出的共享视图）：切换、新建、长按重命名 / 关闭
public struct ThreadSwitcherList: View {
    let items: [ThreadSwitchItem]
    let currentThreadId: String?
    let canStartNewTopic: Bool
    let onSelect: (LuluBotCore.Thread) -> Void
    let onNewTopic: () -> Void
    let onRename: (LuluBotCore.Thread, String) -> Void
    let onClose: (LuluBotCore.Thread) -> Void

    @State private var renameTarget: LuluBotCore.Thread?
    @State private var renameText = ""

    public init(
        items: [ThreadSwitchItem],
        currentThreadId: String?,
        canStartNewTopic: Bool,
        onSelect: @escaping (LuluBotCore.Thread) -> Void,
        onNewTopic: @escaping () -> Void,
        onRename: @escaping (LuluBotCore.Thread, String) -> Void,
        onClose: @escaping (LuluBotCore.Thread) -> Void
    ) {
        self.items = items
        self.currentThreadId = currentThreadId
        self.canStartNewTopic = canStartNewTopic
        self.onSelect = onSelect
        self.onNewTopic = onNewTopic
        self.onRename = onRename
        self.onClose = onClose
    }

    public var body: some View {
        List {
            Section {
                ForEach(items) { item in
                    Button {
                        onSelect(item.thread)
                    } label: {
                        row(for: item)
                    }
                    .buttonStyle(.plain)
                    .nativeContextActions { contextMenu(for: item) }
                }
            }
            Section {
                Button {
                    onNewTopic()
                } label: {
                    Label(L("新话题", "New Topic"), systemImage: "plus.bubble")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .disabled(!canStartNewTopic)
            }
        }
        #if os(iOS)
        .listStyle(.insetGrouped)
        #else
        .listStyle(.inset)
        #endif
        .alert(L("重命名话题", "Rename Topic"), isPresented: Binding(
            get: { renameTarget != nil },
            set: { if !$0 { renameTarget = nil } }
        )) {
            TextField(L("话题名称", "Topic Name"), text: $renameText)
            Button(L("取消", "Cancel"), role: .cancel) { renameTarget = nil }
            Button(L("确定", "OK")) {
                if let target = renameTarget {
                    onRename(target, renameText)
                }
                renameTarget = nil
            }
        }
    }

    /// 长按/右键菜单：仅非默认话题提供重命名与关闭
    private func contextMenu(for item: ThreadSwitchItem) -> MenuModel {
        guard !item.thread.isDefault else { return MenuModel(elements: []) }
        return MenuModel(elements: [
            .action(title: L("重命名…", "Rename…"), icon: .systemImage("pencil")) {
                renameText = item.thread.title
                renameTarget = item.thread
            },
            .action(title: L("关闭话题", "Close Topic"), icon: .systemImage("xmark.circle"), role: .destructive) {
                onClose(item.thread)
            }
        ])
    }

    private func row(for item: ThreadSwitchItem) -> some View {
        HStack(spacing: DS.Spacing.md) {
            Circle()
                .fill(item.isBusy ? BrandTheme.accent : Color.secondary.opacity(0.35))
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                Text(item.thread.title)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if item.thread.isDefault {
                    Text(L("默认话题", "Default Topic"))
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
    let onSelect: (LuluBotCore.Thread) -> Void
    let onNewTopic: () -> Void
    let onRename: (LuluBotCore.Thread, String) -> Void
    let onClose: (LuluBotCore.Thread) -> Void

    public init(
        mirror: EngineMirror,
        bot: Bot,
        currentThreadId: String?,
        onSelect: @escaping (LuluBotCore.Thread) -> Void,
        onNewTopic: @escaping () -> Void,
        onRename: @escaping (LuluBotCore.Thread, String) -> Void,
        onClose: @escaping (LuluBotCore.Thread) -> Void
    ) {
        self.mirror = mirror
        self.bot = bot
        self.currentThreadId = currentThreadId
        self.onSelect = onSelect
        self.onNewTopic = onNewTopic
        self.onRename = onRename
        self.onClose = onClose
    }

    public var body: some View {
        NavigationStack {
            ThreadSwitcherList(
                items: mirror.switchItems(for: bot),
                currentThreadId: currentThreadId,
                canStartNewTopic: mirror.canStartNewTopic(forThread: currentThreadId ?? bot.id),
                onSelect: onSelect,
                onNewTopic: onNewTopic,
                onRename: onRename,
                onClose: onClose
            )
            .navigationTitle(L("话题", "Topics"))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
        }
    }
}
