import LuluBotClient
import LuluBotCore
import SwiftUI

/// 项目列表单张卡片（iOS 项目 Tab 原生分组卡片内容）：名称与时间、最紧要会话动态、态势计数与成员头像组
public struct ProjectCardView: View {
    let data: ProjectListItemData
    /// 多服务器且未按单服筛选时展示在元信息末尾的服务器名
    let serverName: String?

    /// 成员叠放头像最多展示人数
    private static let maxVisibleMembers = 3
    /// 卡片头部项目图标边长
    private static var iconSize: CGFloat { DS.Avatar.md }

    public init(data: ProjectListItemData, serverName: String? = nil) {
        self.data = data
        self.serverName = serverName
    }

    private var project: Project { data.project }
    private var overview: ProjectOverview { data.overview }

    /// 卡片未读角标数：取项目整体未读，覆盖非 headline 会话的未读
    var unreadBadgeCount: Int { overview.unreadCount }

    public var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            headerRow
            statusRow
            Divider()
            metaRow
        }
        .padding(.vertical, DS.Spacing.xs)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    /// 头部：小号首字项目图标 + 项目名 + 最近活跃时间
    private var headerRow: some View {
        HStack(alignment: .center, spacing: DS.Spacing.md) {
            ProjectIcon(
                name: project.name,
                size: Self.iconSize,
                isBusy: overview.isBusy,
                hasWaitingConfirmation: overview.hasWaitingConfirmation
            )
            Text(project.name)
                .font(.headline)
                .foregroundStyle(.primary)
                .lineLimit(1)
                .layoutPriority(1)
            Spacer(minLength: DS.Spacing.xs)
            if let latestActivity = data.latestActivity {
                Text(ChatTimeFormat.listStamp(latestActivity))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
            }
        }
    }

    /// 中部：归档中 / 最紧要会话动态（前缀 + 状态正文 + 未读数）/ 无会话占位
    @ViewBuilder
    private var statusRow: some View {
        if project.status == .archiving {
            HStack(spacing: DS.Spacing.xs) {
                Image(systemName: "lock.fill")
                Text(L("正在归档", "Archiving"))
                Spacer(minLength: 0)
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        } else if let headline = overview.headline {
            HStack(alignment: .center, spacing: DS.Spacing.md) {
                headlineLine(headline)
                    .font(.subheadline)
                    .lineLimit(1)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if unreadBadgeCount > 0 {
                    UnreadCountBadge(count: unreadBadgeCount)
                }
            }
        } else {
            Text(L("还没有会话", "No Sessions Yet"))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// 会话动态文案：跨 Bot 派单用「派单方 → 成员」，普通会话用负责成员名，前缀次要色、正文按状态着色
    private func headlineLine(_ row: ProjectHomeRow) -> Text {
        let detail = Text(row.detailText).foregroundStyle(statusColor(row.statusLevel))
        guard let prefix = row.displayPrefix else { return detail }
        let prefixText = Text("\(prefix)\(L("：", ": "))").foregroundStyle(Color.secondary)
        return Text("\(prefixText)\(detail)")
    }

    /// 状态正文颜色：等你确认橙色突出，工作中主色，空闲与已完成次要色（与项目主页行一致）
    private func statusColor(_ level: ProjectHomeRowStatus) -> Color {
        switch level {
        case .waitingConfirmation: return .orange
        case .working: return .primary
        case .idle, .closed: return .secondary
        }
    }

    /// 底部：细分隔线下方左侧态势计数 + 右侧成员叠放头像组
    private var metaRow: some View {
        HStack(alignment: .center, spacing: DS.Spacing.sm) {
            if metaSegments.isEmpty {
                Spacer(minLength: 0)
            } else {
                metaSummary
                    .font(.footnote)
                    .lineLimit(1)
                    .minimumScaleFactor(DS.Typography.compactMetaMinimumScale)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            memberAvatars
        }
    }

    /// 态势计数分段（零值不显示；归档中不显示计数）
    private var metaSegments: [MetaSegment] {
        guard project.status != .archiving else { return [] }
        var segments: [MetaSegment] = []
        if overview.waitingConfirmationCount > 0 {
            let count = overview.waitingConfirmationCount
            segments.append(MetaSegment(symbol: "exclamationmark.triangle.fill", text: L("\(count) 待确认", "\(count) needs input"), color: .orange))
        }
        if overview.workingThreadCount > 0 {
            let count = overview.workingThreadCount
            segments.append(MetaSegment(
                symbol: "circle.fill",
                symbolColor: BrandTheme.accent,
                symbolFontSize: DS.FontSize.xxs,
                text: L("\(count) 工作中", "\(count) working"),
                color: .primary
            ))
        }
        if overview.openThreadCount > 0 {
            let count = overview.openThreadCount
            segments.append(MetaSegment(symbol: nil, text: L("\(count) 个会话", count == 1 ? "1 session" : "\(count) sessions"), color: .secondary))
        }
        if overview.enabledScheduleCount > 0 {
            segments.append(MetaSegment(
                symbol: "clock",
                text: "\(overview.enabledScheduleCount)",
                color: overview.hasFailedSchedule ? .orange : .secondary
            ))
        }
        if let serverName, !serverName.isEmpty {
            segments.append(MetaSegment(symbol: nil, text: serverName, color: .secondary))
        }
        return segments
    }

    /// 态势元信息拼成单个 Text（内联 SF Symbol），便于整行整体缩放保持单行
    private var metaSummary: Text {
        var result = Text(verbatim: "")
        for (index, segment) in metaSegments.enumerated() {
            if index > 0 {
                result = Text("\(result)\(Text(" · ").foregroundStyle(.tertiary))")
            }
            let text = Text(segment.text).foregroundStyle(segment.color)
            if let symbol = segment.symbol {
                var icon = Text(Image(systemName: symbol))
                if let symbolColor = segment.symbolColor { icon = icon.foregroundStyle(symbolColor) }
                if let symbolFontSize = segment.symbolFontSize { icon = icon.font(.system(size: symbolFontSize)) }
                result = Text("\(result)\(icon) \(text)")
            } else {
                result = Text("\(result)\(text)")
            }
        }
        return result
    }

    /// 成员叠放头像组：最多 3 个，超出以 +N 小圆胶囊收尾，描边与卡片底色一致防粘连
    @ViewBuilder
    private var memberAvatars: some View {
        let visible = Array(overview.memberBots.prefix(Self.maxVisibleMembers))
        let overflow = overview.memberBots.count - visible.count
        if !visible.isEmpty || overflow > 0 {
            HStack(spacing: -DS.Spacing.xs) {
                ForEach(visible) { bot in
                    BotAvatar(bot: bot, size: DS.Avatar.sm)
                        .overlay {
                            Circle().strokeBorder(DS.Surface.groupedCardBackground, lineWidth: DS.Avatar.stackedRimWidth)
                        }
                }
                if overflow > 0 {
                    Text("+\(overflow)")
                        .font(.system(size: DS.FontSize.xs, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: DS.Avatar.sm, height: DS.Avatar.sm)
                        .background(DS.Surface.avatarNeutralFill, in: Circle())
                        .overlay {
                            Circle().strokeBorder(DS.Surface.groupedCardBackground, lineWidth: DS.Avatar.stackedRimWidth)
                        }
                        .accessibilityLabel(L("另有 \(overflow) 位成员", "\(overflow) more members"))
                }
            }
            .fixedSize()
        }
    }
}

/// 单段态势元信息（可选图标、图标独立配色/字号、文案与语义色）
private struct MetaSegment {
    var symbol: String? = nil
    var symbolColor: Color? = nil
    var symbolFontSize: CGFloat? = nil
    let text: String
    let color: Color
}
