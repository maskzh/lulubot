import Foundation
import Testing
@testable import LuluBotCore
@testable import LuluBotIM

@Suite("A2UIFeishuTranslator 测试")
struct A2UIFeishuTranslatorTests {

    @Test("含输入控件的卡片自动套 form 容器并绑定 @path 与主提交按钮")
    func translatesFormCardWithInputsAndPathBindings() throws {
        let components: [[String: A2UIValue]] = [
            [
                "id": .string("root"),
                "component": .string("Column"),
                "children": .array([
                    .string("heading"),
                    .string("div"),
                    .string("env_picker"),
                    .string("tags_picker"),
                    .string("reason_input"),
                    .string("confirm_check"),
                    .string("schedule_dt"),
                    .string("actions_row")
                ])
            ],
            ["id": .string("heading"), "component": .string("Text"), "text": .object(["@path": .string("/headerText")]), "variant": .string("h2")],
            ["id": .string("div"), "component": .string("Divider")],
            [
                "id": .string("env_picker"),
                "component": .string("ChoicePicker"),
                "label": .string("目标环境"),
                "variant": .string("mutuallyExclusive"),
                "value": .object(["@path": .string("/deploy/env")]),
                "options": .array([
                    .object(["label": .string("预发"), "value": .string("staging")]),
                    .object(["label": .string("生产"), "value": .string("prod")])
                ])
            ],
            [
                "id": .string("tags_picker"),
                "component": .string("ChoicePicker"),
                "label": .string("灰度模块"),
                "variant": .string("multipleSelection"),
                "value": .object(["@path": .string("/modules")]),
                "options": .array([
                    .object(["label": .string("网关"), "value": .string("gateway")]),
                    .object(["label": .string("计费"), "value": .string("billing")])
                ])
            ],
            [
                "id": .string("reason_input"),
                "component": .string("TextField"),
                "label": .string("变更说明"),
                "variant": .string("longText"),
                "value": .object(["@path": .string("/reason")])
            ],
            [
                "id": .string("confirm_check"),
                "component": .string("CheckBox"),
                "label": .string("已完成回归测试"),
                "value": .object(["@path": .string("/tested")])
            ],
            [
                "id": .string("schedule_dt"),
                "component": .string("DateTimeInput"),
                "label": .string("发布时间"),
                "enableDate": .bool(true),
                "enableTime": .bool(true),
                "value": .object(["@path": .string("/schedule")])
            ],
            [
                "id": .string("actions_row"),
                "component": .string("Row"),
                "children": .array([.string("cancel_btn"), .string("submit_btn")])
            ],
            [
                "id": .string("cancel_btn"),
                "component": .string("Button"),
                "child": .string("cancel_text"),
                "variant": .string("default"),
                "action": .object(["event": .object(["name": .string("cancel")])])
            ],
            ["id": .string("cancel_text"), "component": .string("Text"), "text": .string("取消")],
            [
                "id": .string("submit_btn"),
                "component": .string("Button"),
                "child": .string("submit_text"),
                "variant": .string("primary"),
                "action": .object([
                    "event": .object([
                        "name": .string("deploy"),
                        "context": .object([
                            "ticket": .string("OPS-100"),
                            "envSnapshot": .object(["@path": .string("/deploy/env")])
                        ])
                    ])
                ])
            ],
            ["id": .string("submit_text"), "component": .string("Text"), "text": .string("确认发布")]
        ]

        let surface = BotSurface(
            id: "surf-deploy-1",
            botId: "bot-ops",
            mode: .blocking,
            status: .active,
            title: "发布审批",
            components: components,
            data: [
                "headerText": .string("请确认发布参数"),
                "deploy": .object(["env": .array([.string("staging")])]),
                "modules": .array([.string("gateway"), .string("billing")]),
                "reason": .string("修复支付超时"),
                "tested": .bool(true),
                "schedule": .string("2026-12-05 10:00")
            ]
        )

        let card = A2UIFeishuTranslator.translateToObject(surface)
        #expect(card["schema"] as? String == "2.0")

        let header = try #require(card["header"] as? [String: Any])
        #expect((header["title"] as? [String: Any])?["content"] as? String == "发布审批")
        #expect(header["template"] as? String == "blue")

        let body = try #require(card["body"] as? [String: Any])
        let bodyElements = try #require(body["elements"] as? [[String: Any]])
        // 检测到输入控件，外层自动包装为 form 容器
        #expect(bodyElements.count == 1)
        let form = try #require(bodyElements.first)
        #expect(form["tag"] as? String == "form")
        #expect(form["name"] as? String == A2UIFeishuTranslator.formName)

        let formElements = try #require(form["elements"] as? [[String: Any]])
        // h2 Text 绑定 @path 正确解析
        #expect(formElements[0]["tag"] as? String == "markdown")
        #expect(formElements[0]["content"] as? String == "## 请确认发布参数")
        // Divider
        #expect(formElements[1]["tag"] as? String == "hr")

        // ChoicePicker 单选 -> select_static
        let singlePicker = try #require(formElements.first { ($0["tag"] as? String) == "select_static" })
        #expect(singlePicker["name"] as? String == "deploy/env")
        #expect(singlePicker["initial_option"] as? String == "staging")

        // ChoicePicker 多选 -> multi_select_static
        let multiPicker = try #require(formElements.first { ($0["tag"] as? String) == "multi_select_static" })
        #expect(multiPicker["name"] as? String == "modules")
        #expect(multiPicker["selected_values"] as? [String] == ["gateway", "billing"])

        // TextField longText -> multiline_text
        let input = try #require(formElements.first { ($0["tag"] as? String) == "input" })
        #expect(input["name"] as? String == "reason")
        #expect(input["input_type"] as? String == "multiline_text")
        #expect(input["default_value"] as? String == "修复支付超时")

        // CheckBox -> checker
        let checker = try #require(formElements.first { ($0["tag"] as? String) == "checker" })
        #expect(checker["name"] as? String == "tested")
        #expect(checker["checked"] as? Bool == true)

        // DateTimeInput (date + time) -> picker_datetime
        let dtPicker = try #require(formElements.first { ($0["tag"] as? String) == "picker_datetime" })
        #expect(dtPicker["name"] as? String == "schedule")
        #expect(dtPicker["initial_datetime"] as? String == "2026-12-05 10:00")

        // Row -> column_set，primary 按钮被选为 form submit
        let row = try #require(formElements.first { ($0["tag"] as? String) == "column_set" })
        let columns = try #require(row["columns"] as? [[String: Any]])
        #expect(columns.count == 2)

        let cancelBtn = try #require((columns[0]["elements"] as? [[String: Any]])?.first)
        #expect(cancelBtn["form_action_type"] == nil)

        let submitBtn = try #require((columns[1]["elements"] as? [[String: Any]])?.first)
        #expect(submitBtn["tag"] as? String == "button")
        #expect(submitBtn["type"] as? String == "primary")
        #expect(submitBtn["form_action_type"] as? String == "submit")

        let behaviors = try #require(submitBtn["behaviors"] as? [[String: Any]])
        let callbackValue = try #require(behaviors.first?["value"] as? [String: Any])
        #expect(callbackValue[A2UIFeishuTranslator.callbackKeySurfaceId] as? String == "surf-deploy-1")
        #expect(callbackValue[A2UIFeishuTranslator.callbackKeyBotId] as? String == "bot-ops")
        #expect(callbackValue[A2UIFeishuTranslator.callbackKeyAction] as? String == "deploy")
        #expect(callbackValue[A2UIFeishuTranslator.callbackKeyMode] as? String == "blocking")
        let ctx = try #require(callbackValue[A2UIFeishuTranslator.callbackKeyContext] as? [String: Any])
        #expect(ctx["ticket"] as? String == "OPS-100")
        #expect(ctx["envSnapshot"] as? [String] == ["staging"])
    }

    @Test("无输入控件的卡片不套 form，Image 按 img_key 与普通 URL 区分渲染")
    func translatesNonFormCardAndImages() throws {
        let components: [[String: A2UIValue]] = [
            [
                "id": .string("root"),
                "component": .string("Card"),
                "child": .string("inner")
            ],
            [
                "id": .string("inner"),
                "component": .string("Column"),
                "children": .array([.string("img_feishu"), .string("img_web"), .string("action_btn")])
            ],
            ["id": .string("img_feishu"), "component": .string("Image"), "url": .string("img_v2_abc123"), "alt": .string("架构图")],
            ["id": .string("img_web"), "component": .string("Image"), "url": .string("https://example.com/pic.png"), "alt": .string("外链图")],
            [
                "id": .string("action_btn"),
                "component": .string("Button"),
                "child": .string("action_text"),
                "action": .object(["event": .object(["name": .string("ack")])])
            ],
            ["id": .string("action_text"), "component": .string("Text"), "text": .string("知道了")]
        ]

        let surface = BotSurface(
            id: "surf-notice",
            botId: "bot-1",
            mode: .interactive,
            status: .active,
            components: components
        )

        let card = A2UIFeishuTranslator.translateToObject(surface)
        let bodyElements = try #require((card["body"] as? [String: Any])?["elements"] as? [[String: Any]])
        #expect(bodyElements.first?["tag"] as? String != "form")

        #expect(bodyElements[0]["tag"] as? String == "img")
        #expect(bodyElements[0]["img_key"] as? String == "img_v2_abc123")

        #expect(bodyElements[1]["tag"] as? String == "markdown")
        #expect(bodyElements[1]["content"] as? String == "[外链图](https://example.com/pic.png)")

        #expect(bodyElements[2]["tag"] as? String == "button")
        #expect(bodyElements[2]["form_action_type"] == nil)
    }

    @Test("终态 resolved 与 dismissed 卡片渲染为无按钮只读态并带状态标记")
    func translatesTerminalReadOnlyCards() throws {
        let components: [[String: A2UIValue]] = [
            ["id": .string("root"), "component": .string("Column"), "children": .array([.string("picker"), .string("btn")])],
            [
                "id": .string("picker"),
                "component": .string("ChoicePicker"),
                "label": .string("环境"),
                "value": .object(["@path": .string("/env")]),
                "options": .array([
                    .object(["label": .string("生产"), "value": .string("prod")])
                ])
            ],
            [
                "id": .string("btn"),
                "component": .string("Button"),
                "child": .string("btn_text"),
                "variant": .string("primary"),
                "action": .object(["event": .object(["name": .string("confirm")])])
            ],
            ["id": .string("btn_text"), "component": .string("Text"), "text": .string("确认")]
        ]

        let resolved = BotSurface(
            id: "surf-resolved",
            botId: "bot-1",
            mode: .blocking,
            status: .resolved,
            title: "发布确认",
            components: components,
            data: ["env": .array([.string("prod")])],
            lastAction: SurfaceActionRecord(name: "confirm")
        )

        let resolvedCard = A2UIFeishuTranslator.translateToObject(resolved)
        #expect((resolvedCard["header"] as? [String: Any])?["template"] as? String == "green")
        let resolvedJSON = try A2UIFeishuTranslator.translateToJSON(resolved)
        #expect(!resolvedJSON.contains("\"tag\":\"button\""))
        #expect(!resolvedJSON.contains("\"tag\":\"form\""))
        #expect(resolvedJSON.contains("**环境**：生产"))
        #expect(resolvedJSON.contains("✅ 已提交（confirm）"))

        var dismissed = resolved
        dismissed.status = .dismissed
        dismissed.lastAction = nil
        let dismissedCard = A2UIFeishuTranslator.translateToObject(dismissed)
        #expect((dismissedCard["header"] as? [String: Any])?["template"] as? String == "grey")
        let dismissedJSON = try A2UIFeishuTranslator.translateToJSON(dismissed)
        #expect(!dismissedJSON.contains("\"tag\":\"button\""))
        #expect(dismissedJSON.contains("已取消"))
    }

    @Test("表格转成飞书 table（列按顺序编号、行取绑定数据），图表转成飞书 chart（多系列分组）")
    func translatesTableAndChart() throws {
        let components: [[String: A2UIValue]] = [
            ["id": .string("root"), "component": .string("Column"), "children": .array([.string("t"), .string("c")])],
            [
                "id": .string("t"), "component": .string("Table"),
                "columns": .array([
                    .object(["key": .string("name"), "label": .string("服务")]),
                    .object(["key": .string("p99"), "label": .string("P99"), "align": .string("end")])
                ]),
                "rows": .object(["@path": .string("/rows")])
            ],
            [
                "id": .string("c"), "component": .string("Chart"), "type": .string("bar"), "title": .string("每日发布"),
                "chartData": .array([
                    .object(["label": .string("周一"), "value": .int(3), "series": .string("成功")]),
                    .object(["label": .string("周一"), "value": .int(1), "series": .string("失败")])
                ])
            ]
        ]
        let surface = BotSurface(
            id: "surf-data", botId: "bot-1", mode: .interactive, status: .active, components: components,
            data: ["rows": .array([.object(["name": .string("api"), "p99": .double(120)])])]
        )

        let card = A2UIFeishuTranslator.translateToObject(surface)
        let elements = try #require((card["body"] as? [String: Any])?["elements"] as? [[String: Any]])

        let table = elements[0]
        #expect(table["tag"] as? String == "table")
        let columns = try #require(table["columns"] as? [[String: Any]])
        #expect(columns.map { $0["display_name"] as? String } == ["服务", "P99"])
        #expect(columns.map { $0["horizontal_align"] as? String } == ["left", "right"])
        let rows = try #require(table["rows"] as? [[String: Any]])
        #expect(rows.count == 1)
        #expect(rows[0]["c0"] as? String == "api")
        #expect(rows[0]["c1"] as? String == "120")

        let chart = elements[1]
        #expect(chart["tag"] as? String == "chart")
        let spec = try #require(chart["chart_spec"] as? [String: Any])
        #expect(spec["type"] as? String == "bar")
        #expect(spec["seriesField"] as? String == "series")
        #expect(spec["xField"] as? [String] == ["label", "series"])
        #expect((spec["title"] as? [String: Any])?["text"] as? String == "每日发布")
        let values = try #require((spec["data"] as? [String: Any])?["values"] as? [[String: Any]])
        #expect(values.count == 2)
        #expect(values[1]["value"] as? Double == 1)
    }

    @Test("卡片带回复结论时，结论放在卡片最上面，下面一条分隔线后接原有内容")
    func putsReplyTextOnTop() throws {
        var surface = BotSurface(
            id: "surf-reply", botId: "bot-1", mode: .interactive, status: .active,
            components: [["id": .string("root"), "component": .string("Text"), "text": .string("正文")]]
        )
        surface.imReplyText = "**结论**：一切正常"
        let elements = try #require((A2UIFeishuTranslator.translateToObject(surface)["body"] as? [String: Any])?["elements"] as? [[String: Any]])
        #expect(elements.map { $0["tag"] as? String } == ["markdown", "hr", "markdown"])
        #expect(elements[0]["content"] as? String == "**结论**：一切正常")
        #expect(elements[2]["content"] as? String == "正文")
    }
}
