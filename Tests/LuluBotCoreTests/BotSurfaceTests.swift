import A2UICore
import BasicCatalog
import Foundation
import Testing
@testable import LuluBotCore

@Suite("BotSurface 与 A2UI render")
struct BotSurfaceTests {
    private let helpers = LuluBotHelpers(mcpPath: "/opt/lulubot-mcp", memoryPath: "/opt/ai-memory")

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lulubot-surface-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func validComponents(label: String = "确认发布") -> [[String: A2UIValue]] {
        [
            ["id": .string("root"), "component": .string("Column"), "children": .array([.string("title"), .string("picker"), .string("submit")])],
            ["id": .string("title"), "component": .string("Text"), "text": .string(label)],
            [
                "id": .string("picker"),
                "component": .string("ChoicePicker"),
                "label": .string("目标环境"),
                "variant": .string("mutuallyExclusive"),
                "value": .object(["@path": .string("/env")]),
                "options": .array([
                    .object(["label": .string("预发"), "value": .string("staging")]),
                    .object(["label": .string("生产"), "value": .string("prod")])
                ])
            ],
            [
                "id": .string("submit"),
                "component": .string("Button"),
                "child": .string("submit_text"),
                "variant": .string("primary"),
                "action": .object(["event": .object(["name": .string("deploy")])])
            ],
            ["id": .string("submit_text"), "component": .string("Text"), "text": .string("确认")]
        ]
    }

    @Test("BotSurface 持久化到 surfaces.json 并支持更新与删除 Bot 时清理")
    func surfacePersistenceAndUpdate() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BotStore(rootURL: root)
        let bot = Bot(id: "bot-1", name: "测试", agentId: "codex", workspacePath: root.path)
        try store.upsertBot(bot)

        let imSource = IMMessageSource(channelId: "feishu", channelKind: .feishu, chatId: "oc_123", messageId: "om_456", chatType: .direct)
        let surface = BotSurface(
            id: "surf-1",
            botId: bot.id,
            taskId: "task-1",
            imSource: imSource,
            imMessageId: "om_card_1",
            mode: .interactive,
            status: .active,
            title: "发布确认",
            components: validComponents(),
            data: ["env": .array([.string("staging")])]
        )
        try store.upsertSurface(surface)

        #expect(FileManager.default.fileExists(atPath: store.surfacesFileURL.path))
        let loaded = try #require(store.surface(id: "surf-1"))
        #expect(loaded.imSource == imSource)
        #expect(loaded.imMessageId == "om_card_1")
        #expect(loaded.mode == .interactive)
        #expect(loaded.status == .active)
        #expect(loaded.data == ["env": .array([.string("staging")])])

        let action = SurfaceActionRecord(name: "deploy", context: ["step": .int(1)], data: ["env": .array([.string("prod")])])
        let updated = try store.updateSurface(id: "surf-1") {
            $0.status = .resolved
            $0.lastAction = action
        }
        #expect(updated?.status == .resolved)
        #expect(updated?.lastAction?.name == "deploy")
        #expect(store.surface(id: "surf-1")?.lastAction?.context == ["step": .int(1)])

        try store.deleteBot(id: bot.id)
        #expect(store.loadSurfaces().isEmpty)
    }

    @Test("JSONSerialization 解析出的布尔值与 0 / 1 数字区分开")
    func foundationBooleansStayBooleans() throws {
        let object = try JSONSerialization.jsonObject(with: Data(#"{"on":true,"one":1,"zero":0,"pi":1.5}"#.utf8))
        #expect(A2UIValue(foundationObject: object) == .object(["on": .bool(true), "one": .int(1), "zero": .int(0), "pi": .double(1.5)]))
    }

    @Test("内置的基础组件目录标识与官方 BasicCatalog 一致")
    func basicCatalogURIMatchesLibrary() {
        #expect(BotSurface.basicCatalogURI == V10BasicCatalog.catalogURI)
    }

    @Test("A2UISurfaceValidator 校验合法与非法 A2UI v1.0 组件树")
    func validatorChecksComponents() async throws {
        // 合法组件树通过校验
        try await A2UISurfaceValidator.validate(
            surfaceId: "valid-1",
            components: validComponents(),
            data: ["env": .array([.string("staging")])]
        )

        // 空数组应报错
        await #expect(throws: A2UISurfaceValidator.ValidationFailure.self) {
            try await A2UISurfaceValidator.validate(surfaceId: "empty", components: [], data: nil)
        }

        // 缺少 root 节点应报错
        await #expect(throws: A2UISurfaceValidator.ValidationFailure.self) {
            try await A2UISurfaceValidator.validate(
                surfaceId: "no-root",
                components: [["id": .string("only"), "component": .string("Text"), "text": .string("hello")]],
                data: nil
            )
        }

        // 未知组件类型应报错
        await #expect(throws: A2UISurfaceValidator.ValidationFailure.self) {
            try await A2UISurfaceValidator.validate(
                surfaceId: "unknown-comp",
                components: [["id": .string("root"), "component": .string("NonExistentWidget")]],
                data: nil
            )
        }

        // 悬空子组件引用应报错
        await #expect(throws: A2UISurfaceValidator.ValidationFailure.self) {
            try await A2UISurfaceValidator.validate(
                surfaceId: "dangling",
                components: [["id": .string("root"), "component": .string("Column"), "children": .array([.string("missing_child")])]],
                data: nil
            )
        }
    }

    @Test("render interactive 模式立即返回、关联任务并支持传入 surface_id 原地更新")
    func renderCardInteractiveAndInPlaceUpdate() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BotStore(rootURL: root.appendingPathComponent("home"))
        let dispatcher = BotDispatcher(store: store, runtime: HerdrCoreRuntime(bundledHCPath: "/nonexistent", hcCandidatePaths: []), helpers: helpers)
        let bot = try dispatcher.createBot(name: "Ops", summary: nil, agentId: "codex", instructions: nil)
        let task = try store.writeInboxBundle(for: bot, prompt: "帮我准备发布", context: ContextEnvelope())
        let collab = BotCollaboration(dispatcher: dispatcher, caller: bot)

        let raw = try await collab.renderCard(
            taskId: task.id,
            title: "发布单",
            mode: .interactive,
            components: validComponents(label: "版本 v1.0"),
            data: ["env": .array([.string("staging")])]
        )
        let decoded = try JSONDecoder().decode([String: String].self, from: Data(raw.utf8))
        let surfaceId = try #require(decoded["surface_id"])
        #expect(decoded["status"] == "active")

        // 回复任务时自动将关联的 surfaceId 写入 TaskReply.surfaceIds
        _ = try store.setReply(toTask: task.id, text: "已生成发布卡片")
        let updatedTask = try #require(store.loadTasks().first { $0.id == task.id })
        #expect(updatedTask.reply?.surfaceIds == [surfaceId])

        // 传入同一 surface_id 原地更新卡片
        let updatedRaw = try await collab.renderCard(
            surfaceId: surfaceId,
            title: "发布单（已更新）",
            mode: .interactive,
            components: validComponents(label: "版本 v1.1"),
            data: ["env": .array([.string("prod")])]
        )
        let updatedDecoded = try JSONDecoder().decode([String: String].self, from: Data(updatedRaw.utf8))
        #expect(updatedDecoded["surface_id"] == surfaceId)
        #expect(store.loadSurfaces().count == 1)
        let stored = try #require(store.surface(id: surfaceId))
        #expect(stored.title == "发布单（已更新）")
        #expect(stored.data == ["env": .array([.string("prod")])])
    }

    @Test("interactive 卡片提交后等待 Bot 处理，Bot 用同一 surface_id 重新渲染即结束等待")
    func interactiveCardAwaitsBotAfterSubmit() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BotStore(rootURL: root.appendingPathComponent("home"))
        let dispatcher = BotDispatcher(store: store, runtime: HerdrCoreRuntime(bundledHCPath: "/nonexistent", hcCandidatePaths: []), helpers: helpers)
        let bot = try dispatcher.createBot(name: "Ops", summary: nil, agentId: "codex", instructions: nil)
        let collab = BotCollaboration(dispatcher: dispatcher, caller: bot)
        let raw = try await collab.renderCard(mode: .interactive, components: validComponents(), data: ["env": .array([.string("staging")])])
        let surfaceId = try #require(try JSONDecoder().decode([String: String].self, from: Data(raw.utf8))["surface_id"])
        #expect(store.surface(id: surfaceId)?.isAwaitingBot == false)

        // 用户提交（与 BotEngine.submitSurfaceAction 写入一致）
        _ = try store.updateSurface(id: surfaceId) { $0.lastAction = SurfaceActionRecord(name: "deploy") }
        #expect(store.surface(id: surfaceId)?.isAwaitingBot == true)

        _ = try await collab.renderCard(surfaceId: surfaceId, mode: .interactive, components: validComponents(label: "已发布"))
        #expect(store.surface(id: surfaceId)?.isAwaitingBot == false)
    }

    @Test("render blocking 模式超时自动标记 dismissed 并返回提示")
    func renderCardBlockingTimeout() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BotStore(rootURL: root.appendingPathComponent("home"))
        let dispatcher = BotDispatcher(store: store, runtime: HerdrCoreRuntime(bundledHCPath: "/nonexistent", hcCandidatePaths: []), helpers: helpers)
        let bot = try dispatcher.createBot(name: "Ops", summary: nil, agentId: "codex", instructions: nil)
        let collab = BotCollaboration(dispatcher: dispatcher, caller: bot)

        let result = try await collab.renderCard(
            title: "超时卡片",
            mode: .blocking,
            components: validComponents(),
            pollInterval: .milliseconds(15),
            timeout: .milliseconds(50)
        )
        #expect(result.contains("已超时"))
        let saved = try #require(store.loadSurfaces().first)
        #expect(saved.status == .dismissed)
    }

    @Test("render blocking 模式轮询被取消时自动标记 dismissed，且 setReply 不收录 blocking 卡片")
    func renderCardBlockingCancellationAndSetReplyFiltering() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BotStore(rootURL: root.appendingPathComponent("home"))
        let dispatcher = BotDispatcher(store: store, runtime: HerdrCoreRuntime(bundledHCPath: "/nonexistent", hcCandidatePaths: []), helpers: helpers)
        let bot = try dispatcher.createBot(name: "Ops", summary: nil, agentId: "codex", instructions: nil)
        let task = try store.writeInboxBundle(for: bot, prompt: "检查配置", context: ContextEnvelope())
        let collab = BotCollaboration(dispatcher: dispatcher, caller: bot)

        let blockingTask = Task {
            try await collab.renderCard(
                surfaceId: "surf-blocking-cancel",
                taskId: task.id,
                title: "确认继续",
                mode: .blocking,
                components: validComponents(),
                pollInterval: .milliseconds(20),
                timeout: .seconds(10)
            )
        }
        // 等待卡片落盘后取消轮询任务
        var persisted = false
        for _ in 0..<50 {
            if store.surface(id: "surf-blocking-cancel")?.status == .active {
                persisted = true
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(persisted)
        blockingTask.cancel()
        _ = await blockingTask.result
        #expect(store.surface(id: "surf-blocking-cancel")?.status == .dismissed)

        // 再挂一张同任务的 interactive 卡片，setReply 仅收录 interactive 卡片 ID
        _ = try await collab.renderCard(
            surfaceId: "surf-interactive-keep",
            taskId: task.id,
            title: "结果摘要",
            mode: .interactive,
            components: validComponents()
        )
        _ = try store.setReply(toTask: task.id, text: "已完成")
        let updatedTask = try #require(store.loadTasks().first { $0.id == task.id })
        #expect(updatedTask.reply?.surfaceIds == ["surf-interactive-keep"])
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

    @Test("render 自动继承关联任务或当前运行中 IM 任务的 imSource 与 taskId")
    func renderCardAutoInheritsIMSource() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BotStore(rootURL: root.appendingPathComponent("home"))
        let dispatcher = BotDispatcher(store: store, runtime: HerdrCoreRuntime(bundledHCPath: "/nonexistent", hcCandidatePaths: []), helpers: helpers)
        let bot = try dispatcher.createBot(name: "FeishuOps", summary: nil, agentId: "codex", instructions: nil)
        let collab = BotCollaboration(dispatcher: dispatcher, caller: bot)

        let feishuSource = IMMessageSource(
            channelId: "feishu-main",
            channelKind: .feishu,
            chatId: "oc_chat_1",
            messageId: "om_msg_1",
            chatType: .direct
        )
        var runningTask = try store.writeInboxBundle(
            for: bot,
            prompt: "[飞书单聊] 帮我审批发布",
            imSource: feishuSource,
            context: ContextEnvelope()
        )
        runningTask.status = .running
        try store.upsertTask(runningTask)

        // 1. 不传 taskId：自动关联当前 Bot 正在运行的带 imSource 任务
        let autoRaw = try await collab.renderCard(
            title: "自动继承",
            mode: .interactive,
            components: validComponents()
        )
        let autoDecoded = try JSONDecoder().decode([String: String].self, from: Data(autoRaw.utf8))
        let autoSurfaceId = try #require(autoDecoded["surface_id"])
        let autoSurface = try #require(store.surface(id: autoSurfaceId))
        #expect(autoSurface.taskId == runningTask.id)
        #expect(autoSurface.imSource == feishuSource)

        // 2. 显式传入 taskId：同样继承该任务的 imSource
        let explicitRaw = try await collab.renderCard(
            taskId: runningTask.id,
            title: "显式传入",
            mode: .interactive,
            components: validComponents()
        )
        let explicitDecoded = try JSONDecoder().decode([String: String].self, from: Data(explicitRaw.utf8))
        let explicitSurfaceId = try #require(explicitDecoded["surface_id"])
        let explicitSurface = try #require(store.surface(id: explicitSurfaceId))
        #expect(explicitSurface.taskId == runningTask.id)
        #expect(explicitSurface.imSource == feishuSource)
    }

    @Test("数据绑定写成 {\"path\": …}（A2UI 文档写法）时统一成 @path，校验通过且控件可编辑")
    func plainPathBindingIsNormalized() async throws {
        let components: [[String: A2UIValue]] = [
            ["id": .string("root"), "component": .string("Column"), "children": .array([.string("note")])],
            ["id": .string("note"), "component": .string("TextField"), "label": .string("备注"), "value": .object(["path": .string("/note")])],
        ]
        let normalized = BotSurface.normalizingBindings(components)
        #expect(normalized[1]["value"] == .object(["@path": .string("/note")]))
        // 只有单个 path 键的对象才是绑定，其余原样保留
        #expect(normalized[0] == components[0])
        try await A2UISurfaceValidator.validate(surfaceId: "path-key", components: normalized, data: ["note": .string("")])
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
        // 存盘与飞书翻译读的是 components，render 入口同样要去掉重复引用
        let cleaned = BotSurface.droppingDuplicateChildren(components)
        #expect(cleaned[0]["children"] == .array([.string("intro"), .string("submit")]))
        #expect(Array(cleaned[1...]) == Array(components[1...]))
    }
}
