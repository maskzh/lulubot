import LuluBotClient
import LuluBotCore
import SwiftUI

/// 项目会话行内容（Mac 侧栏与 iOS 项目 Tab 共用）：成员头像 + 标题 + 时间，第二行状态 / 摘要（跨 Bot 派单时带「派单方 → 成员：」前缀），右侧未读数；
/// 两端只在尺寸档位上不同，选中 / 悬停 / 滑动等交互外壳由各端包裹；按行数据判等，项目内其他会话推送时未变化的行跳过重建
public struct ProjectThreadRow: View, Equatable {
    /// 行尺寸档位
    public struct Metrics: Equatable, Sendable {
        /// 成员头像边长
        public let avatarSize: CGFloat
        /// 头像与正文间距
        let avatarSpacing: CGFloat
        /// 标题行与第二行间距
        let lineSpacing: CGFloat
        /// 行内元素（标题与时间、摘要与未读）间距
        let itemSpacing: CGFloat

        /// iOS 项目 Tab：大头像、宽松间距
        public static let list = Metrics(avatarSize: DS.Avatar.xl, avatarSpacing: DS.Spacing.lg, lineSpacing: DS.Spacing.xs, itemSpacing: DS.Spacing.md)
        /// Mac 侧栏：小一档头像、紧凑间距
        public static let sidebar = Metrics(avatarSize: DS.Avatar.lg, avatarSpacing: DS.Spacing.md, lineSpacing: DS.Spacing.xxs, itemSpacing: DS.Spacing.xs)
    }

    let row: ProjectHomeRow
    let metrics: Metrics

    public init(row: ProjectHomeRow, metrics: Metrics) {
        self.row = row
        self.metrics = metrics
    }

    public var body: some View {
        HStack(alignment: .center, spacing: metrics.avatarSpacing) {
            avatar
            VStack(alignment: .leading, spacing: metrics.lineSpacing) {
                HStack(alignment: .center, spacing: metrics.itemSpacing) {
                    // 会话嵌套在项目下：标题用 body 常规字重，有未读升 semibold，与项目名（headline）拉开层级
                    Text(row.thread.title)
                        .font(row.unreadCount > 0 ? DS.Typography.listItemTitleUnread : DS.Typography.listItemTitle)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .layoutPriority(1)
                    Spacer(minLength: metrics.itemSpacing)
                    Text(ChatTimeFormat.listStamp(row.lastActiveAt))
                        .font(DS.Typography.listMeta)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize()
                }
                HStack(alignment: .center, spacing: metrics.itemSpacing) {
                    row.detailLine
                        .fixedPreviewLines(1, font: DS.Typography.listMeta)
                    if row.unreadCount > 0 {
                        UnreadCountBadge(count: row.unreadCount)
                    }
                }
                // 单行预览低于未读角标高度时由本行补足，出现角标不引起行高跳动
                .frame(minHeight: DS.Control.unreadBadgeHeight)
            }
            // 分隔线两端分别对齐右侧正文左缘与右缘（iOS 列表生效，Mac 侧栏无分隔线）
            .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
            .alignmentGuide(.listRowSeparatorTrailing) { $0[.trailing] }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(row.thread.title)，\(row.previewText)")
    }

    @ViewBuilder
    private var avatar: some View {
        if let bot = row.bot {
            BotAvatar(bot: bot, size: metrics.avatarSize, status: row.avatarStatus)
        } else {
            AvatarNeutralCircle()
                .frame(width: metrics.avatarSize, height: metrics.avatarSize)
        }
    }
}

public extension ProjectHomeRow {
    /// 第二行正文颜色：等你确认橙色突出，工作中主色清晰可读，空闲使用次要色
    var detailColor: Color {
        switch statusLevel {
        case .waitingConfirmation: return DS.StatusColor.blocked
        case .working: return .primary
        case .idle: return .secondary
        }
    }

    /// 第二行正文：有跨 Bot 派单前缀时以次要色显示前缀与冒号，正文按状态等级着色（Mac 项目窗口与共享行共用）
    var detailLine: Text {
        let detail = Text(detailText).foregroundStyle(detailColor)
        guard let prefix = prefixText, !prefix.isEmpty else { return detail }
        let prefixText = Text("\(prefix)\(L("：", ": "))").foregroundStyle(Color.secondary)
        return Text("\(prefixText)\(detail)")
    }

    /// 头像状态圆点：等你确认 / 工作中对应运行时状态，空闲不显示
    var avatarStatus: BotRuntimeState? {
        switch statusLevel {
        case .waitingConfirmation: return .blocked
        case .working: return .working
        case .idle: return nil
        }
    }
}
