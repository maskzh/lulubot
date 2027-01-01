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

    @Test("ProjectHomeRow 展示前缀统一：派单取 prefixText，普通会话取负责成员名")
    func projectHomeRowDisplayText() {
        let bot = Bot(id: "bot-lumi", name: "Lumi", agentId: "codex", workspacePath: "/tmp/lumi")
        let thread = BotThread(id: "t-1", botId: bot.id, projectId: "prj-1", title: "会话", kind: .user)
        let dispatch = ProjectHomeRow(
            thread: thread, bot: bot, dispatcher: nil, statusLevel: .working,
            statusText: "正在编码…", prefixText: "Claude → Lumi", summary: "",
            unreadCount: 0, lastActiveAt: Date(timeIntervalSince1970: 1)
        )
        #expect(dispatch.displayPrefix == "Claude → Lumi")
        #expect(dispatch.displayText == "Claude → Lumi\(L("：", ": "))正在编码…")

        let ordinary = ProjectHomeRow(
            thread: thread, bot: bot, dispatcher: nil, statusLevel: .working,
            statusText: "思考中", prefixText: nil, summary: "",
            unreadCount: 0, lastActiveAt: Date(timeIntervalSince1970: 1)
        )
        #expect(ordinary.displayPrefix == "Lumi")
        #expect(ordinary.displayText == "Lumi\(L("：", ": "))思考中")

        let idle = ProjectHomeRow(
            thread: thread, bot: bot, dispatcher: nil, statusLevel: .idle,
            statusText: "空闲", prefixText: nil, summary: "最新回复",
            unreadCount: 0, lastActiveAt: Date(timeIntervalSince1970: 1)
        )
        #expect(idle.displayText == "Lumi\(L("：", ": "))最新回复")
    }

    @Test("TabBar 角标：激活的 Tab 不显示未读，未激活 Tab 显示，无未读不显示")
    func tabBadgeHiddenWhenSelected() {
        #expect(UnreadCountBadge.tabBadgeValue(for: 5, isSelected: true) == nil)
        #expect(UnreadCountBadge.tabBadgeValue(for: 5, isSelected: false) == "5")
        #expect(UnreadCountBadge.tabBadgeValue(for: 0, isSelected: false) == nil)
    }

    @Test("ProjectListRow 单行、两行与无会话占位高度完全一致")
    func projectListRowMatchesHeightAcrossLineCounts() {
        let project = Self.makeProject()
        func row(_ summary: String?) -> ProjectListRow {
            let headline = summary.map {
                ProjectHomeRow(
                    thread: BotThread(id: "t-1", botId: "bot-lead", projectId: project.id, title: "会话", kind: .user),
                    bot: nil, dispatcher: nil, statusLevel: .idle, statusText: "", prefixText: nil,
                    summary: $0, unreadCount: 0, lastActiveAt: Date(timeIntervalSince1970: 1)
                )
            }
            let overview = ProjectOverview(project: project, leadName: nil, memberCount: 1, isBusy: false, unreadCount: 0, headline: headline)
            return ProjectListRow(
                data: ProjectListItemData(project: project, overview: overview, latestActivity: nil),
                metrics: .list,
                rimColor: DS.Surface.pageBackground
            )
        }
        let emptyHeight = Self.measureHeight(row(nil))
        let oneLineEN = Self.measureHeight(row("Ready"))
        let twoLineEN = Self.measureHeight(row("This is a fairly long English preview description that wraps across two lines"))
        let oneLineZH = Self.measureHeight(row("准备就绪"))
        let twoLineZH = Self.measureHeight(row("这是一段较长的中文列表预览描述用于验证折行成两行后的实际渲染高度"))

        #expect(emptyHeight == twoLineZH)
        #expect(oneLineEN == twoLineZH)
        #expect(twoLineEN == twoLineZH)
        #expect(oneLineZH == twoLineZH)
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
