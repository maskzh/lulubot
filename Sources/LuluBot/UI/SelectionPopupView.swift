import LuluBotClient
import LuluBotCore
import LuluBotDesign
import Observation
import SwiftUI

@MainActor
@Observable
final class SelectionPopupState {
    var envelope: MessageAttachments?
    /// 点过「更多」：展开显示全部会话
    var isExpanded = false
}

/// 划词浮条内容：Liquid Glass 紧凑胶囊，横向排列跨服务器 Bot / 群聊头像（悬停显示名称，点击默认进入编辑）；
/// 会话超出直接展示数量时末尾显示「更多」按钮，点击后原地展开显示全部会话头像
struct SelectionPopupView: View {
    @Bindable var state: AppState
    let popupState: SelectionPopupState
    let maxVisibleTargets: Int
    let onTapTarget: (ConversationRef) -> Void
    let onHoverTarget: (ConversationRef, String, Int, Bool) -> Void
    let onTapMore: () -> Void
    let onHoverMore: (Int, Bool) -> Void

    /// 头像按钮直径（紧凑点击热区与圆形悬停高亮）
    static let avatarButtonSize: CGFloat = DS.Avatar.md
    /// 头像尺寸
    private static let avatarSize: CGFloat = DS.Avatar.sm
    /// 胶囊内边距（与头像按钮圆严格同心：12pt 半径 + 4pt 内边距 = 16pt 胶囊端圆半径）
    static let capsulePadding: CGFloat = DS.Spacing.xs
    /// 窗口外缘给 Liquid Glass 投影预留的透明留白
    static let outerPadding: CGFloat = DS.Spacing.xs
    /// 紧凑胶囊高度（头像按钮直径 + 上下内边距）
    private static let capsuleHeight: CGFloat = avatarButtonSize + capsulePadding * 2

    private var visibleItems: [ServerConversationItem<ConversationModels>] {
        let items = state.sortedConversationItems
        return popupState.isExpanded ? items : Array(items.prefix(maxVisibleTargets))
    }

    private var hasMore: Bool {
        !popupState.isExpanded && state.sortedConversationItems.count > maxVisibleTargets
    }

    var body: some View {
        let items = visibleItems
        HStack(spacing: DS.Spacing.xxs) {
            ForEach(Array(items.enumerated()), id: \.element.ref) { index, item in
                targetButton(item, index: index)
            }
            if hasMore {
                moreButton(index: items.count)
            }
        }
        .padding(.horizontal, Self.capsulePadding)
        .frame(height: Self.capsuleHeight)
        .glassEffect(.regular, in: .capsule)
        // 留出少量外边距避免 Liquid Glass 边缘投影被无边框窗口裁切
        .padding(Self.outerPadding)
    }

    private func targetButton(_ item: ServerConversationItem<ConversationModels>, index: Int) -> some View {
        let mirror = item.connection.session.mirror
        let target = item.target
        return Button {
            onTapTarget(item.ref)
        } label: {
            Group {
                switch target {
                case .bot(let bot):
                    BotAvatar(bot: bot, size: Self.avatarSize, status: mirror.status(of: bot).state)
                case .group(let group):
                    GroupAvatar(
                        members: mirror.members(of: group),
                        size: Self.avatarSize,
                        isBusy: !mirror.busyMembers(of: group).isEmpty
                    )
                }
            }
            .frame(width: Self.avatarButtonSize, height: Self.avatarButtonSize)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .hoverRow(in: Circle())
        .environment(\.remoteFiles, item.connection.session.remoteFiles)
        .onHover { hovering in
            onHoverTarget(item.ref, target.name, index, hovering)
        }
        .accessibilityLabel(L("发送到 \(target.name)", "Compose for \(target.name)"))
    }

    private func moreButton(index: Int) -> some View {
        Button {
            onTapMore()
        } label: {
            Image(systemName: "ellipsis")
                .font(.body.weight(.medium))
                .foregroundStyle(.secondary)
                .frame(width: Self.avatarButtonSize, height: Self.avatarButtonSize)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .hoverRow(in: Circle())
        .onHover { hovering in
            onHoverMore(index, hovering)
        }
        .accessibilityLabel(L("更多会话", "More Conversations"))
    }
}
