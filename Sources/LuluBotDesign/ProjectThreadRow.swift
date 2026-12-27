import LuluBotClient
import LuluBotCore
import SwiftUI

/// 项目主页单条话题行（Mac 与 iOS 共用）：成员头像 + 标题 + 时间，第二行「成员：」或「派单方 → 成员：」+ 状态/摘要，右侧未读数
public struct ProjectThreadRow: View {
    let row: ProjectHomeRow

    public init(row: ProjectHomeRow) {
        self.row = row
    }

    public var body: some View {
        HStack(alignment: .center, spacing: DS.Spacing.md) {
            avatar
            VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                HStack(alignment: .firstTextBaseline, spacing: DS.Spacing.sm) {
                    Text(row.thread.title)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: DS.Spacing.xs)
                    Text(ChatTimeFormat.listStamp(row.lastActiveAt))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize()
                }
                Text(row.previewText)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            if row.unreadCount > 0 {
                UnreadCountBadge(count: row.unreadCount)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(row.thread.title)，\(row.previewText)")
    }

    @ViewBuilder
    private var avatar: some View {
        if let bot = row.bot {
            BotAvatar(bot: bot, size: DS.Avatar.md, status: avatarStatus)
        } else {
            Circle()
                .fill(DS.Surface.avatarNeutralFill)
                .frame(width: DS.Avatar.md, height: DS.Avatar.md)
        }
    }

    /// 头像状态圆点：等你确认 / 工作中对应运行时状态，空闲与已关闭不显示
    private var avatarStatus: BotRuntimeState? {
        switch row.statusLevel {
        case .waitingConfirmation: return .blocked
        case .working: return .working
        case .idle, .closed: return nil
        }
    }
}
