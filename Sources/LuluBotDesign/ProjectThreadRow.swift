import LuluBotClient
import LuluBotCore
import SwiftUI

/// 项目主页单条话题行（Mac 与 iOS 共用）：成员大头像 + 标题 + 时间，第二行状态/摘要（跨 Bot 派单时带「派单方 → 成员：」前缀），右侧未读数；
/// 按行数据判等，项目内其他会话推送时未变化的行跳过重建
public struct ProjectThreadRow: View, Equatable {
    let row: ProjectHomeRow

    public init(row: ProjectHomeRow) {
        self.row = row
    }

    public var body: some View {
        HStack(alignment: .center, spacing: DS.Spacing.lg) {
            avatar
            VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                HStack(alignment: .center, spacing: DS.Spacing.md) {
                    // 会话嵌套在项目下：标题用 body 常规字重，有未读升 semibold，与项目名（headline）拉开层级（同 Mac 项目树）
                    Text(row.thread.title)
                        .font(row.unreadCount > 0 ? DS.Typography.listItemTitleUnread : DS.Typography.listItemTitle)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .layoutPriority(1)
                    Spacer(minLength: DS.Spacing.xs)
                    Text(ChatTimeFormat.listStamp(row.lastActiveAt))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize()
                }
                HStack(alignment: .center, spacing: DS.Spacing.md) {
                    row.detailLine
                        .font(.subheadline)
                        .lineLimit(1)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if row.unreadCount > 0 {
                        UnreadCountBadge(count: row.unreadCount)
                    }
                }
            }
            // 分隔线两端分别对齐右侧正文左缘与右缘，与首页会话列表一致
            .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
            .alignmentGuide(.listRowSeparatorTrailing) { $0[.trailing] }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(row.thread.title)，\(row.previewText)")
    }

    @ViewBuilder
    private var avatar: some View {
        if let bot = row.bot {
            BotAvatar(bot: bot, size: DS.Avatar.xl, status: row.avatarStatus)
        } else {
            AvatarNeutralCircle()
                .frame(width: DS.Avatar.xl, height: DS.Avatar.xl)
        }
    }
}

public extension ProjectHomeRow {
    /// 第二行正文颜色：等你确认橙色突出，工作中主色清晰可读，空闲与已完成使用次要色
    var detailColor: Color {
        switch statusLevel {
        case .waitingConfirmation: return DS.StatusColor.blocked
        case .working: return .primary
        case .idle, .closed: return .secondary
        }
    }

    /// 第二行正文：有跨 Bot 派单前缀时以次要色显示前缀与冒号，正文按状态等级着色（Mac 项目窗口与共享行共用）
    var detailLine: Text {
        let detail = Text(detailText).foregroundStyle(detailColor)
        guard let prefix = prefixText, !prefix.isEmpty else { return detail }
        let prefixText = Text("\(prefix)\(L("：", ": "))").foregroundStyle(Color.secondary)
        return Text("\(prefixText)\(detail)")
    }

    /// 头像状态圆点：等你确认 / 工作中对应运行时状态，空闲与已完成不显示
    var avatarStatus: BotRuntimeState? {
        switch statusLevel {
        case .waitingConfirmation: return .blocked
        case .working: return .working
        case .idle, .closed: return nil
        }
    }
}
