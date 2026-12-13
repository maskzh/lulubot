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

/// 划词浮条内容：Liquid Glass 紧凑胶囊，横向排列 Bot / 群聊头像（悬停显示名称，点击默认进入编辑）；
/// 会话超出直接展示数量时末尾显示「更多」按钮，点击后原地展开显示全部会话头像
struct SelectionPopupView: View {
    @Bindable var state: AppState
    let popupState: SelectionPopupState
    let maxVisibleTargets: Int
    let onTapTarget: (ChatTarget) -> Void
    let onHoverTarget: (ChatTarget, Int, Bool) -> Void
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

    private var visibleTargets: [ChatTarget] {
        popupState.isExpanded ? state.railTargets : Array(state.railTargets.prefix(maxVisibleTargets))
    }

    private var hasMore: Bool {
        !popupState.isExpanded && state.railTargets.count > maxVisibleTargets
    }

    var body: some View {
        HStack(spacing: DS.Spacing.xxs) {
            ForEach(Array(visibleTargets.enumerated()), id: \.element.id) { index, target in
                targetButton(target, index: index)
            }
            if hasMore {
                moreButton(index: visibleTargets.count)
            }
        }
        .padding(.horizontal, Self.capsulePadding)
        .frame(height: Self.capsuleHeight)
        .glassEffect(.regular, in: .capsule)
        // 留出少量外边距避免 Liquid Glass 边缘投影被无边框窗口裁切
        .padding(Self.outerPadding)
    }

    private func targetButton(_ target: ChatTarget, index: Int) -> some View {
        Button {
            onTapTarget(target)
        } label: {
            Group {
                switch target {
                case .bot(let bot):
                    BotAvatar(bot: bot, size: Self.avatarSize, status: state.status(of: bot).state)
                case .group(let group):
                    GroupAvatar(
                        members: state.members(of: target),
                        size: Self.avatarSize,
                        isBusy: !state.busyMembers(of: group).isEmpty
                    )
                }
            }
            .frame(width: Self.avatarButtonSize, height: Self.avatarButtonSize)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .hoverRow(in: Circle())
        .onHover { hovering in
            onHoverTarget(target, index, hovering)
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
