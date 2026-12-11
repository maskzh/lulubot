import Foundation
import Testing
@testable import LuluBotCore

@Suite("已提交卡片的提交内容摘要")
struct SurfaceSubmissionSummaryTests {
    private func surface(
        status: BotSurface.Status = .resolved,
        components: [[String: A2UIValue]],
        action: SurfaceActionRecord?
    ) -> BotSurface {
        BotSurface(id: "s", botId: "b", mode: .blocking, status: status, title: "发版参数", components: components, lastAction: action)
    }

    private let formComponents: [[String: A2UIValue]] = [
        ["id": .string("root"), "component": .string("Column"), "children": .array([.string("version"), .string("push"), .string("note"), .string("go")])],
        [
            "id": .string("version"), "component": .string("ChoicePicker"), "label": .string("发布版本号"),
            "options": .array([
                .object(["label": .string("0.5.0（推荐）"), "value": .string("0.5.0")]),
                .object(["label": .string("0.4.9"), "value": .string("0.4.9")]),
            ]),
            "value": .object(["@path": .string("/version")]),
        ],
        ["id": .string("push"), "component": .string("CheckBox"), "label": .string("推送 main"), "value": .object(["@path": .string("/pushMain")])],
        ["id": .string("note"), "component": .string("TextField"), "label": .string("备注"), "value": .object(["@path": .string("/note")])],
        ["id": .string("go"), "component": .string("Button"), "child": .string("go_text"), "action": .object(["event": .object(["name": .string("confirm")])])],
        ["id": .string("go_text"), "component": .string("Text"), "text": .string("确认发布")],
    ]

    @Test("表单卡片：选择题显示选项文字，勾选框显示是 / 否，空文本框不显示")
    func formFields() {
        let action = SurfaceActionRecord(name: "confirm", data: [
            "version": .array([.string("0.5.0")]),
            "pushMain": .bool(true),
            "note": .string(""),
        ])
        let fields = surface(components: formComponents, action: action).submissionSummary
        #expect(fields == [
            SurfaceSubmittedField(label: "发布版本号", value: "0.5.0（推荐）"),
            SurfaceSubmittedField(label: "推送 main", value: L("是", "Yes")),
        ])
    }

    @Test("没有输入控件的卡片：显示用户点的按钮")
    func buttonOnly() {
        let components: [[String: A2UIValue]] = [
            ["id": .string("root"), "component": .string("Row"), "children": .array([.string("go")])],
            ["id": .string("go"), "component": .string("Button"), "child": .string("go_text"), "action": .object(["event": .object(["name": .string("go")])])],
            ["id": .string("go_text"), "component": .string("Text"), "text": .string("开始截图")],
        ]
        let fields = surface(components: components, action: SurfaceActionRecord(name: "go", data: [:])).submissionSummary
        #expect(fields == [SurfaceSubmittedField(label: nil, value: "开始截图")])
    }

    @Test("已取消或未提交的卡片没有提交内容")
    func noSubmission() {
        #expect(surface(status: .dismissed, components: formComponents, action: nil).submissionSummary.isEmpty)
        #expect(surface(status: .active, components: formComponents, action: nil).submissionSummary.isEmpty)
    }
}
