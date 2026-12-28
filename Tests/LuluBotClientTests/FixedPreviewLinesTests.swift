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

    @Test("ProjectCardView 在无会话、归档中、多状态并存与成员超出三种时均可正常排版")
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
            return ProjectCardView(data: data, serverName: serverName).frame(width: 320)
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
}
#endif
