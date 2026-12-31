#if os(macOS)
import AppKit
import LuluBotClient
import LuluBotCore
import SwiftUI
import Testing
@testable import LuluBotDesign

@MainActor
@Suite("固定行数列表预览等高")
struct FixedPreviewLinesTests {
    /// 测试用固定列表宽度（模拟常规侧栏内容宽度）
    private static let rowWidth: CGFloat = 220

    private static func makeProject() -> Project {
        Project(
            id: "prj-test",
            name: "测试项目",
            leadBotId: "bot-lead",
            memberBotIds: ["bot-lead"]
        )
    }

    private static func measureHeight(_ view: some View) -> CGFloat {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: view.frame(width: Self.rowWidth))
        host.layoutSubtreeIfNeeded()
        return host.fittingSize.height
    }

    @Test("fixedPreviewLines 在空串、单行、两行与超长混排文本下高度完全一致")
    func fixedPreviewLinesInvariantAcrossContents() {
        let samples = [
            "",
            "Ready",
            "This is a fairly long English preview description that wraps across two lines",
            "准备就绪",
            "这是一段较长的中文列表预览描述用于验证折行成两行后的实际渲染高度",
            "这是一段非常非常非常非常非常非常非常非常非常长的三行中文预览描述用于验证截断后的高度不会变化",
            "好的 👍🎉 这是一段带表情符号的较长中文预览描述用来验证混排高度稳定",
        ]
        let heights = samples.map { text in
            Self.measureHeight(Text(text).fixedPreviewLines(2, font: .subheadline))
        }
        let expected = heights[0]
        #expect(expected > 0)
        for height in heights {
            #expect(height == expected)
        }

        // 拼接富文本（如项目会话行的「成员：动态」）同样保持完全一致高度
        let oneLineDetail = Self.measureHeight(
            Text("\(Text("Lumi：").foregroundStyle(Color.secondary))\(Text("等待确认").foregroundStyle(Color.orange))")
                .fixedPreviewLines(2, font: .subheadline)
        )
        let twoLineDetail = Self.measureHeight(
            Text("\(Text("Lumi：").foregroundStyle(Color.secondary))\(Text("正在执行测试并整理验证报告，完成后会同步更新项目看板").foregroundStyle(Color.primary))")
                .fixedPreviewLines(2, font: .subheadline)
        )
        #expect(oneLineDetail == expected)
        #expect(twoLineDetail == expected)
    }

    @Test("ProjectIcon 首字派生：去首尾空白取首字符、拉丁字母大写、空串回退")
    func projectIconInitialDerivation() {
        #expect(ProjectIcon.initial(for: "lulubot") == "L")
        #expect(ProjectIcon.initial(for: "有赞龙虾") == "有")
        #expect(ProjectIcon.initial(for: "  spaced name ") == "S")
        #expect(ProjectIcon.initial(for: "  \n ") == nil)
        #expect(ProjectIcon.initial(for: "") == nil)
        // 空项目名渲染回退分支不崩溃且保持图标尺寸
        let emptyHeight = Self.measureHeight(ProjectIcon(name: "", size: DS.Avatar.md))
        let initialHeight = Self.measureHeight(ProjectIcon(name: "lulubot", size: DS.Avatar.md))
        #expect(emptyHeight > 0)
        #expect(emptyHeight == initialHeight)
    }

    @Test("ProjectIcon 圆角恒按 0.24 比例从边长派生，跨尺寸保持统一几何比例")
    func projectIconCornerRadius() {
        for size in [DS.Avatar.xs, DS.Avatar.md, DS.Avatar.lg, DS.Avatar.xl] {
            let icon = ProjectIcon(name: "lulubot", size: size)
            #expect(icon.cornerRadius == size * ProjectIcon.cornerRadiusRatio)
            #expect(icon.cornerRadius > 0)
            #expect(icon.cornerRadius < size / 2)
        }
        #expect(DS.Popover.iconSize == DS.Avatar.lg)
    }

    @Test("ProjectIcon 徽标状态：无忙碌呼吸态，仅等你确认时为阻塞橙点")
    func projectIconBadgeState() {
        let idle = ProjectIcon(name: "lulubot", size: DS.Avatar.md)
        #expect(idle.badgeState == .offline)
        #expect(BotStatusBadgeKind.resolve(state: idle.badgeState) == .none)
        let waiting = ProjectIcon(name: "lulubot", size: DS.Avatar.md, hasWaitingConfirmation: true)
        #expect(waiting.badgeState == .blocked)
        #expect(BotStatusBadgeKind.resolve(state: waiting.badgeState) == .blocked)
    }

    @Test("ProjectHomeRow 展示前缀统一：派单取 prefixText，普通会话取负责成员名")
    func projectHomeRowDisplayText() {
        let bot = Bot(id: "bot-lumi", name: "Lumi", agentId: "codex", workspacePath: "/tmp/lumi")
        let thread = BotThread(id: "t-1", botId: bot.id, projectId: "prj-1", title: "会话", kind: .user)
        let dispatch = ProjectHomeRow(
            thread: thread, bot: bot, dispatcher: nil, statusLevel: .working,
            statusText: "正在编码…", prefixText: "Claude → Lumi", summary: "",
            unreadCount: 0, isClosed: false, lastActiveAt: Date(timeIntervalSince1970: 1)
        )
        #expect(dispatch.displayPrefix == "Claude → Lumi")
        #expect(dispatch.displayText == "Claude → Lumi\(L("：", ": "))正在编码…")

        let ordinary = ProjectHomeRow(
            thread: thread, bot: bot, dispatcher: nil, statusLevel: .working,
            statusText: "思考中", prefixText: nil, summary: "",
            unreadCount: 0, isClosed: false, lastActiveAt: Date(timeIntervalSince1970: 1)
        )
        #expect(ordinary.displayPrefix == "Lumi")
        #expect(ordinary.displayText == "Lumi\(L("：", ": "))思考中")

        let idle = ProjectHomeRow(
            thread: thread, bot: bot, dispatcher: nil, statusLevel: .idle,
            statusText: "空闲", prefixText: nil, summary: "最新回复",
            unreadCount: 0, isClosed: false, lastActiveAt: Date(timeIntervalSince1970: 1)
        )
        #expect(idle.displayText == "Lumi\(L("：", ": "))最新回复")
    }

    @Test("ProjectListItemRow 未读角标取项目整体未读：headline 未读为 0 而其他会话未读为 2 时显示 2")
    func projectCardViewUnreadUsesProjectOverview() {
        let project = Project(id: "prj-card", name: "测试项目", leadBotId: "lead")
        let members = [
            Bot(id: "lead", name: "成员0", agentId: "codex", workspacePath: "/tmp/lead", isLead: true),
            Bot(id: "member", name: "成员1", agentId: "codex", workspacePath: "/tmp/member"),
        ]
        let thread = BotThread(id: "t-1", botId: "member", projectId: project.id, title: "会话", kind: .user)
        let headline = ProjectHomeRow(
            thread: thread, bot: members[1], dispatcher: nil, statusLevel: .working,
            statusText: "思考中", prefixText: nil, summary: "", unreadCount: 0,
            isClosed: false, lastActiveAt: Date(timeIntervalSince1970: 1)
        )
        let overview = ProjectOverview(
            project: project, leadName: members[0].name, memberCount: members.count,
            isBusy: true, unreadCount: 2,
            openThreadCount: 2, workingThreadCount: 1,
            headline: headline, memberBots: members
        )
        let data = ProjectListItemData(project: project, overview: overview, latestActivity: Date(timeIntervalSince1970: 1))
        let card = ProjectListItemRow(data: data)
        #expect(headline.unreadCount == 0)
        #expect(card.unreadBadgeCount == 2)
    }

    @Test("ProjectListRow 单行、两行与空描述高度完全一致")
    func projectListRowMatchesHeightAcrossLineCounts() {
        let project = Self.makeProject()
        let emptyHeight = Self.measureHeight(ProjectListRow(project: project, subtitle: ""))
        let oneLineEN = Self.measureHeight(ProjectListRow(project: project, subtitle: "Ready"))
        let twoLineEN = Self.measureHeight(ProjectListRow(
            project: project,
            subtitle: "This is a fairly long English preview description that wraps across two lines"
        ))
        let oneLineZH = Self.measureHeight(ProjectListRow(project: project, subtitle: "准备就绪"))
        let twoLineZH = Self.measureHeight(ProjectListRow(
            project: project,
            subtitle: "这是一段较长的中文列表预览描述用于验证折行成两行后的实际渲染高度"
        ))

        #expect(emptyHeight == twoLineZH)
        #expect(oneLineEN == twoLineZH)
        #expect(twoLineEN == twoLineZH)
        #expect(oneLineZH == twoLineZH)
    }

    @Test("ProjectListItemRow 在无会话、归档中、多状态并存与成员超出三种时均可正常排版")
    func projectCardViewBoundaryStatesMeasure() {
        let project = Project(id: "prj-card", name: "测试项目", leadBotId: "lead")
        let members = (0..<5).map { index in
            Bot(id: "bot-\(index)", name: "成员\(index)", agentId: "codex", workspacePath: "/tmp/\(index)", isLead: index == 0)
        }
        func card(
            project: Project = project,
            headline: ProjectHomeRow? = nil,
            waiting: Int = 0,
            working: Int = 0,
            open: Int = 0,
            schedules: Int = 0,
            failedSchedule: Bool = false,
            serverName: String? = nil
        ) -> some View {
            let overview = ProjectOverview(
                project: project,
                leadName: "成员0",
                memberCount: members.count,
                hasWaitingConfirmation: waiting > 0,
                isBusy: working > 0,
                unreadCount: 0,
                openThreadCount: open,
                waitingConfirmationCount: waiting,
                workingThreadCount: working,
                headline: headline,
                memberBots: members,
                enabledScheduleCount: schedules,
                hasFailedSchedule: failedSchedule
            )
            let data = ProjectListItemData(project: project, overview: overview, latestActivity: Date(timeIntervalSince1970: 1_800_000_000))
            return ProjectListItemRow(data: data, serverName: serverName).frame(width: 320)
        }
        let thread = BotThread(id: "t-1", botId: "bot-1", projectId: project.id, title: "会话", kind: .user)
        let waitingRow = ProjectHomeRow(
            thread: thread, bot: members[1], dispatcher: nil, statusLevel: .waitingConfirmation,
            statusText: "等你确认", prefixText: nil, summary: "", unreadCount: 2,
            isClosed: false, lastActiveAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
        let workingRow = ProjectHomeRow(
            thread: thread, bot: members[1], dispatcher: members[0], statusLevel: .working,
            statusText: "正在编码…", prefixText: "成员0 → 成员1", summary: "", unreadCount: 0,
            isClosed: false, lastActiveAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
        var archiving = project
        archiving.status = .archiving

        let states: [CGFloat] = [
            Self.measureHeight(card()),
            Self.measureHeight(card(headline: waitingRow, waiting: 1, working: 1, open: 5, schedules: 2, failedSchedule: true, serverName: "远程服务器")),
            Self.measureHeight(card(headline: workingRow, working: 1, open: 1)),
            Self.measureHeight(card(project: archiving)),
        ]
        #expect(states.allSatisfy { $0 > 0 })
    }

    @Test("BotAvatar emoji 相对圆底比例按尺寸自动收敛，始终与首页大头像留白对齐")
    func botAvatarEmojiScaleBySize() {
        #expect(BotAvatarView.emojiScale(for: DS.Avatar.xs) == BotAvatarView.compactEmojiScale)
        #expect(BotAvatarView.emojiScale(for: DS.Avatar.sm) == BotAvatarView.compactEmojiScale)
        #expect(BotAvatarView.emojiScale(for: DS.Avatar.md) == BotAvatarView.compactEmojiScale)
        let lgScale = BotAvatarView.emojiScale(for: DS.Avatar.lg)
        #expect(lgScale > BotAvatarView.compactEmojiScale)
        #expect(lgScale < BotAvatarView.defaultEmojiScale)
        #expect(BotAvatarView.emojiScale(for: DS.Avatar.xl) == BotAvatarView.defaultEmojiScale)
        #expect(BotAvatarView.emojiScale(for: DS.Avatar.detail) == BotAvatarView.defaultEmojiScale)
    }

    @Test("BotAvatarStack 正常排版含溢出 +N 胶囊与非溢出场景")
    func botAvatarStackLayout() {
        let bots = (0..<5).map {
            Bot(id: "b-\($0)", name: "成员\($0)", agentId: "claude-code", workspacePath: "/tmp/b-\($0)", avatar: "🦊")
        }
        let overflowHeight = Self.measureHeight(BotAvatarStack(bots: bots, avatarSize: DS.Avatar.sm))
        let exactHeight = Self.measureHeight(BotAvatarStack(bots: Array(bots.prefix(3)), avatarSize: DS.Avatar.sm))
        #expect(overflowHeight > 0)
        #expect(abs(overflowHeight - exactHeight) < 1)
    }
}
#endif
