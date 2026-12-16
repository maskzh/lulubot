import A2UICore
import BasicCatalog
import Foundation
import Testing
@testable import LuluBotCore

@Suite("BotSurface 模型与 A2UI 客户端预处理")
struct BotSurfaceTests {
    @Test("JSONSerialization 解析出的布尔值与 0 / 1 数字区分开")
    func foundationBooleansStayBooleans() throws {
        let obj = try JSONSerialization.jsonObject(with: Data(#"{"flag":true,"zero":0,"one":1,"off":false}"#.utf8))
        let value = try #require(A2UIValue(foundationObject: obj))
        #expect(value == .object(["flag": .bool(true), "zero": .int(0), "one": .int(1), "off": .bool(false)]))
    }

    @Test("TaskReply 兼容旧 tasks.json（不含 surfaceIds 字段）并支持含 surfaceIds 的编解码")
    func taskReplySurfaceIdsCompatibility() throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601

        let legacyJSON = #"{"text":"旧回复","createdAt":"2026-12-01T10:00:00Z"}"#
        let legacyReply = try decoder.decode(TaskReply.self, from: Data(legacyJSON.utf8))
        #expect(legacyReply.text == "旧回复")
        #expect(legacyReply.surfaceIds == nil)

        let modern = TaskReply(text: "带卡片回复", surfaceIds: ["surf-a", "surf-b"])
        let encoded = try encoder.encode(modern)
        let roundTrip = try decoder.decode(TaskReply.self, from: encoded)
        #expect(roundTrip.surfaceIds == ["surf-a", "surf-b"])
    }

    @Test("数据绑定写成 {\"path\": …}（A2UI 文档写法）时统一成 @path")
    func plainPathBindingIsNormalized() {
        let components: [[String: A2UIValue]] = [
            ["id": .string("root"), "component": .string("Column"), "children": .array([.string("note")])],
            ["id": .string("note"), "component": .string("TextField"), "label": .string("备注"), "value": .object(["path": .string("/note")])],
        ]
        let normalized = BotSurface.normalizingBindings(components)
        #expect(normalized[1]["value"] == .object(["@path": .string("/note")]))
        // 只有单个 path 键的对象才是绑定，其余原样保留
        #expect(normalized[0] == components[0])
    }

    @Test("Button 的 child 文字又被列进父容器 children 时只作按钮标签，不再渲染成独立一行")
    @MainActor
    func buttonChildListedInParentIsNotRenderedTwice() throws {
        let components: [[String: A2UIValue]] = [
            ["id": .string("root"), "component": .string("Column"), "children": .array([.string("intro"), .string("submit"), .string("submit_text")])],
            ["id": .string("intro"), "component": .string("Text"), "text": .string("开工前需要你定三件事")],
            ["id": .string("submit"), "component": .string("Button"), "child": .string("submit_text"), "variant": .string("primary"),
             "action": .object(["event": .object(["name": .string("confirm")])])],
            ["id": .string("submit_text"), "component": .string("Text"), "text": .string("确认并开工")],
        ]
        let processor = MessageProcessor(
            catalogs: [BasicCatalog.makeCatalog(version: .v10)],
            validationConfig: ValidationConfig(protocolVersion: .v10)
        )
        defer { processor.dispose() }
        let envelope = try BotSurface.makeCreateSurfaceEnvelopeData(surfaceId: "dup-child", components: components, data: nil)
        processor.process(messages: try AgentToRendererMessage.parseAll(from: envelope, protocolVersion: .v10))
        let root = try #require(processor.surfaceGroupModel["dup-child"]?.rootNode)
        #expect(root.children(for: "children").map(\.id) == ["intro", "submit"])
        let cleaned = BotSurface.droppingDuplicateChildren(components)
        #expect(cleaned[0]["children"] == .array([.string("intro"), .string("submit")]))
        #expect(Array(cleaned[1...]) == Array(components[1...]))
    }
}
