#if os(macOS)
import AppKit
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
}
#endif
