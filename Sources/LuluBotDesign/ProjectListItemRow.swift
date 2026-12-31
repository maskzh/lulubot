import LuluBotClient
import LuluBotCore
import SwiftUI

/// iOS 项目 Tab 列表行（与 Bot 列表同为 `.plain` 通栏行）：名称与时间、最紧要会话动态、态势计数与成员头像组；
/// 按展示数据判等，后台推送时未变化的行跳过重建
public struct ProjectListItemRow: View, Equatable {
    let data: ProjectListItemData
    /// 多服务器且未按单服筛选时展示在元信息末尾的服务器名
    let serverName: String?
    /// 项目名字号：介于 headline（17pt）与 title3（20pt）之间，随动态字号按 headline 等比缩放
    @ScaledMetric(relativeTo: .headline) private var titleFontSize: CGFloat = 18.5

    /// 只按展示数据判等（动态字号变化由环境触发重建，不参与判等）
    nonisolated public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.data == rhs.data && lhs.serverName == rhs.serverName
    }

    public init(data: ProjectListItemData, serverName: String? = nil) {
        self.data = data
        self.serverName = serverName
    }

    private var project: Project { data.project }
    private var overview: ProjectOverview { data.overview }

    /// 行未读角标数：取项目整体未读，覆盖非 headline 会话的未读
    var unreadBadgeCount: Int { overview.unreadCount }

    public var body: some View {
        Group {
            if metaSegments.isEmpty {
                // 无计数（如还没有会话）时不留空的底行，头像移到右侧与两行文字垂直居中
                HStack(alignment: .center, spacing: DS.Spacing.md) {
                    VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                        headerRow
                        statusRow
                    }
                    memberAvatars
                }
            } else {
                VStack(alignment: .leading, spacing: DS.Spacing.sm) {
                    headerRow
                    statusRow
                    metaRow
                        .padding(.top, DS.Spacing.xxs)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    /// 头部：项目名 + 最近活跃时间；项目名比 headline 略大，与下方同为主色的工作中动态拉开层级
    private var headerRow: some View {
        HStack(alignment: .center, spacing: DS.Spacing.md) {
            Text(project.name)
                .font(.system(size: titleFontSize, weight: .semibold))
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

    /// 中部：归档中 / 最紧要会话动态（前缀 + 状态正文，右侧附项目未读数）/ 无会话占位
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
        } else if !statusLines.isEmpty {
            // 未读数字相对整个动态区垂直居中（多条工作中会话时不挂在首行）
            HStack(alignment: .center, spacing: DS.Spacing.sm) {
                VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                    ForEach(statusLines) { row in
                        sessionLine(row)
                    }
                }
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

    /// 展示的会话动态：有工作中会话时最多展示 `maxWorkingRows` 条，否则回退最紧要的一条
    private var statusLines: [ProjectHomeRow] {
        overview.workingRows.isEmpty ? overview.headline.map { [$0] } ?? [] : overview.workingRows
    }

    /// 单条会话动态行：负责成员小头像紧贴动态文案
    private func sessionLine(_ row: ProjectHomeRow) -> some View {
        HStack(alignment: .center, spacing: DS.Spacing.xs) {
            if let bot = row.bot {
                BotAvatar(bot: bot, size: DS.Avatar.xs)
            }
            headlineLine(row)
                .font(.subheadline)
                .lineLimit(1)
                .multilineTextAlignment(.leading)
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
        case .waitingConfirmation: return DS.StatusColor.blocked
        case .working: return .primary
        case .idle, .closed: return .secondary
        }
    }

    /// 底部：左侧态势计数（工作中时行首带呼吸圆点）+ 右侧成员头像组（上下居中对齐）
    private var metaRow: some View {
        HStack(alignment: .center, spacing: DS.Spacing.sm) {
            HStack(alignment: .center, spacing: DS.Spacing.xs) {
                if isWorking {
                    BreathingDot.standard(color: DS.StatusColor.working)
                        .frame(width: DS.Control.projectWorkingDotSize, height: DS.Control.projectWorkingDotSize)
                }
                metaSummary
                    .font(.footnote)
                    .lineLimit(1)
                    .minimumScaleFactor(DS.Typography.compactMetaMinimumScale)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            memberAvatars
        }
    }

    /// 是否有工作中会话（归档中不显示）
    private var isWorking: Bool {
        project.status != .archiving && overview.workingThreadCount > 0
    }

    /// 态势计数分段（零值不显示；归档中不显示计数）
    private var metaSegments: [MetaSegment] {
        guard project.status != .archiving else { return [] }
        var segments: [MetaSegment] = []
        // 工作中排首位，紧跟行首呼吸圆点
        if overview.workingThreadCount > 0 {
            let count = overview.workingThreadCount
            segments.append(MetaSegment(symbol: nil, text: L("\(count) 工作中", "\(count) working"), color: .primary))
        }
        if overview.waitingConfirmationCount > 0 {
            let count = overview.waitingConfirmationCount
            segments.append(MetaSegment(symbol: "exclamationmark.triangle.fill", text: L("\(count) 待确认", "\(count) needs input"), color: DS.StatusColor.blocked))
        }
        if overview.openThreadCount > 0 {
            let count = overview.openThreadCount
            segments.append(MetaSegment(symbol: nil, text: L("\(count) 个会话", count == 1 ? "1 session" : "\(count) sessions"), color: .secondary))
        }
        if overview.enabledScheduleCount > 0 {
            segments.append(MetaSegment(
                symbol: "clock",
                text: "\(overview.enabledScheduleCount)",
                color: overview.hasFailedSchedule ? DS.StatusColor.warning : .secondary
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
                let icon = Text(Image(systemName: symbol)).foregroundStyle(segment.color)
                result = Text("\(result)\(icon) \(text)")
            } else {
                result = Text("\(result)\(text)")
            }
        }
        return result
    }

    /// 成员头像组：负责人（成员列表首位）在前，最多露出 3 个，其余折叠为「+N」，复用共享稳定组件 `BotAvatarStack`
    private var memberAvatars: some View {
        BotAvatarStack(
            bots: overview.memberBots,
            avatarSize: DS.Avatar.sm,
            rimColor: DS.Surface.pageBackground
        )
    }
}

/// 单段态势元信息（可选图标、文案与语义色）
private struct MetaSegment {
    var symbol: String? = nil
    let text: String
    let color: Color
}
