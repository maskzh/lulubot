import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 设置 → 能力 → 划词浮条的目标列表：逐个 Bot / 群聊开关显示，并支持拖动调整浮条中的顺序
struct SelectionPopupTargetsSection: View {
    @Bindable var state: AppState
    /// 列表行头像直径
    private static let avatarSize: CGFloat = DS.Avatar.xl
    /// 拖拽把手占位宽度（与设置页小图标按钮热区一致）
    private static let dragHandleWidth: CGFloat = DS.Control.smallIconButtonSize
    /// 当前拖拽悬停的目标 key，用于高亮落点
    @State private var dropTargetKey: String?

    private var itemsByRef: [ConversationRef: ServerConversationItem<ConversationModels>] {
        Dictionary(uniqueKeysWithValues: state.sortedConversationItems.map { ($0.ref, $0) })
    }

    var body: some View {
        let targets = state.selectionPopupTargets
        let items = itemsByRef
        Section {
            ForEach(targets) { target in
                if let item = items[target.ref] {
                    row(item: item, isEnabled: target.isEnabled)
                }
            }
        } header: {
            Text(L("划词浮条 Bot 列表", "Selection Bar Bots"))
        } footer: {
            Text(L(
                "关闭的 Bot 不会出现在划词浮条中；拖动左侧把手调整显示顺序，顺序与浮条中的头像一致。",
                "Disabled Bots are hidden from the Selection Bar; drag the handle to reorder them."
            ))
        }
    }

    private func row(item: ServerConversationItem<ConversationModels>, isEnabled: Bool) -> some View {
        let mirror = item.connection.session.mirror
        let target = item.target
        let key = item.ref.compositeKey
        return HStack(spacing: DS.Spacing.md) {
            Image(systemName: "line.3.horizontal")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .frame(width: Self.dragHandleWidth)
                .contentShape(Rectangle())
                .draggable(key)
                .help(L("拖动调整顺序", "Drag to reorder"))
                .accessibilityLabel(L("拖动调整顺序", "Drag to reorder"))

            Group {
                switch target {
                case .bot(let bot):
                    BotAvatar(bot: bot, size: Self.avatarSize)
                case .group(let group):
                    GroupAvatar(members: mirror.members(of: group), size: Self.avatarSize)
                }
            }
            .environment(\.remoteFiles, item.connection.session.remoteFiles)

            VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                Text(target.name)
                    .lineLimit(1)
                if state.isMultiServer {
                    Text(state.serverTitle(for: item.connection.id))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: DS.Spacing.md)

            Toggle("", isOn: Binding(
                get: { isEnabled },
                set: { state.setSelectionPopupTarget(item.ref, enabled: $0) }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .accessibilityLabel(L("在划词浮条中显示 \(target.name)", "Show \(target.name) in Selection Bar"))
        }
        .padding(.vertical, DS.Spacing.xxs)
        .background {
            if dropTargetKey == key {
                RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous)
                    .fill(BrandTheme.subtleTintFill)
            }
        }
        .dropDestination(for: String.self) { dropped, _ in
            guard let sourceKey = dropped.first, let source = ConversationRef(rawValue: sourceKey) else { return false }
            state.moveSelectionPopupTarget(source, to: item.ref)
            dropTargetKey = nil
            return true
        } isTargeted: { targeted in
            if targeted {
                dropTargetKey = key
            } else if dropTargetKey == key {
                dropTargetKey = nil
            }
        }
    }
}
