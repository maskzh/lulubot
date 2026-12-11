import Foundation
import LuluBotCore
import Testing

@Suite("Artifacts 本地存储、链接解析与 Bot 工具组门控")
struct ArtifactStoreTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lulubot-artifact-tests-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("发布、增量版本迭代（v1 → v2）、按版本读取、列表与删除")
    func publishVersionReadListDelete() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ArtifactStore(rootURL: root)

        let v1 = try store.publish(
            id: "calc-demo",
            title: "复利计算器",
            description: "第一版",
            botId: "bot-1",
            botName: "Lulu",
            html: "<h1>v1</h1>",
            files: ["app.js": "console.log('v1')"]
        )
        #expect(v1.id == "calc-demo")
        #expect(v1.currentVersion == 1)
        #expect(v1.versions.count == 1)
        #expect(v1.versions[0].fileCount == 2)

        let v2 = try store.publish(
            id: "calc-demo",
            title: "复利计算器 Pro",
            botId: "bot-1",
            botName: "Lulu",
            html: "<h1>v2</h1>"
        )
        #expect(v2.currentVersion == 2)
        #expect(v2.versions.count == 2)
        #expect(v2.description == "第一版")

        // 指定 v1 仍可读旧版本，不传版本读最新 v2
        #expect(try store.readFileText(id: "calc-demo", version: 1).text == "<h1>v1</h1>")
        #expect(try store.readFileText(id: "calc-demo", version: 1, relativePath: "app.js").text == "console.log('v1')")
        #expect(try store.readFileText(id: "calc-demo").text == "<h1>v2</h1>")

        #expect(store.list().map(\.id) == ["calc-demo"])
        #expect(store.list(botId: "bot-1").count == 1)
        #expect(store.list(botId: "bot-other").isEmpty)

        try store.delete(id: "calc-demo")
        #expect(store.list().isEmpty)
    }

    @Test("支持 source_dir 目录打包，且跳过逃逸符号链接")
    func publishFromSourceDirectory() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let src = root.appendingPathComponent("site", isDirectory: true)
        try FileManager.default.createDirectory(at: src.appendingPathComponent("assets", isDirectory: true), withIntermediateDirectories: true)
        try "<!doctype html><script src='assets/main.js'></script>".write(to: src.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        try "window.ok = true;".write(to: src.appendingPathComponent("assets/main.js"), atomically: true, encoding: .utf8)

        let store = ArtifactStore(rootURL: root)
        let meta = try store.publish(title: "静态站点", sourceDir: src.path)
        let files = try store.listFiles(id: meta.id)
        #expect(files == ["assets/main.js", "index.html"])
        let resolved = try store.resolveFile(id: meta.id, relativePath: "assets/main.js")
        #expect(resolved.mimeType == "application/javascript; charset=utf-8")
    }

    @Test("拒绝非法 ID、路径穿越与缺少 index.html")
    func rejectsUnsafeInputs() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ArtifactStore(rootURL: root)

        #expect(throws: ArtifactStore.StoreError.self) {
            try store.publish(id: "../evil", title: "Bad", html: "<h1>x</h1>")
        }
        #expect(throws: ArtifactStore.StoreError.self) {
            try store.publish(id: "good-id", title: "Bad File", html: "<h1>x</h1>", files: ["../secret.txt": "nope"])
        }
        #expect(throws: ArtifactStore.StoreError.self) {
            try store.publish(id: "no-entry", title: "Missing HTML", files: ["style.css": "body{}"])
        }
    }

    @Test("ArtifactReference 统一解析 artifact:// 与 /a/... 链接")
    func parsesCanonicalAndHTTPArtifactURLs() throws {
        let r1 = ArtifactReference.parse(try #require(URL(string: "artifact://demo-app")))
        #expect(r1 == ArtifactReference(id: "demo-app", version: nil, assetPath: nil))
        #expect(r1?.httpPath == "/a/demo-app/")
        #expect(r1?.canonicalURLString == "artifact://demo-app")

        let r2 = ArtifactReference.parse(try #require(URL(string: "artifact://demo-app/v2")))
        #expect(r2 == ArtifactReference(id: "demo-app", version: 2, assetPath: nil))
        #expect(r2?.httpPath == "/a/demo-app/v2/")

        let r3 = ArtifactReference.parse(try #require(URL(string: "http://127.0.0.1:7788/a/demo-app/v3/assets/app.js")))
        #expect(r3 == ArtifactReference(id: "demo-app", version: 3, assetPath: "assets/app.js"))

        let r4 = ArtifactReference.parse(try #require(URL(string: "https://mac.ts.net/a/demo-app/")))
        #expect(r4 == ArtifactReference(id: "demo-app", version: nil, assetPath: nil))

        #expect(ArtifactReference.parse(try #require(URL(string: "https://example.com/blog/post"))) == nil)
        #expect(ArtifactReference.parse(try #require(URL(string: "artifact://demo-app/../secret"))) == nil)
    }

    @Test("从回复 Markdown 提取 Artifact 卡片列表并按 URL 去重")
    func extractsArtifactLinksFromMarkdown() {
        let md = """
        做好了 👉 [复利计算器](artifact://compound-calc)
        旧版对比：[复利 v1](artifact://compound-calc/v1)
        重复引用：artifact://compound-calc
        裸链接：artifact://arch-diagram
        """
        let links = ArtifactReference.extractLinks(from: md)
        #expect(links.count == 3)
        #expect(links[0] == ArtifactLink(title: "复利计算器", reference: ArtifactReference(id: "compound-calc")))
        #expect(links[1] == ArtifactLink(title: "复利 v1", reference: ArtifactReference(id: "compound-calc", version: 1)))
        #expect(links[2] == ArtifactLink(title: "arch-diagram", reference: ArtifactReference(id: "arch-diagram")))
    }

    @Test("BotToolGroup 核心组不可关闭，可选组合并为 7 项，Bot 指令模板按开启的工具组裁剪段落且解码忽略未知项")
    func botToolGroupGatingAndInstructions() throws {
        #expect(BotToolGroup.optionalGroups == [.cards, .artifacts, .collaboration, .schedules, .subagents, .memory, .appleServices])
        #expect(BotToolGroup.appleServices.systemImage == "apple.logo")

        var bot = Bot(name: "翻译助手", agentId: "claude-code", workspacePath: "/tmp/bot-translate")
        // 默认全部开启
        #expect(BotToolGroup.allCases.allSatisfy { bot.isToolGroupEnabled($0) })

        // 核心组不可关闭
        bot = bot.togglingToolGroup(.core, enabled: false)
        #expect(bot.isToolGroupEnabled(.core) == true)

        // 关闭可选组（含协作与统一的 Apple 服务组）后指令模板不再包含对应段落（关闭协作同时移除群聊段落）
        bot = bot
            .togglingToolGroup(.artifacts, enabled: false)
            .togglingToolGroup(.cards, enabled: false)
            .togglingToolGroup(.collaboration, enabled: false)
            .togglingToolGroup(.schedules, enabled: false)
            .togglingToolGroup(.subagents, enabled: false)
            .togglingToolGroup(.memory, enabled: false)
            .togglingToolGroup(.appleServices, enabled: false)
        let rendered = BotInstructions.render(BotInstructions.defaultTemplate, for: bot)
        #expect(rendered.contains("`reply`"))
        #expect(!rendered.contains("artifact_publish"))
        #expect(!rendered.contains("render"))
        #expect(!rendered.contains("bot_message_send"))
        #expect(!rendered.contains("**群聊**"))
        #expect(!rendered.contains("schedule_create"))
        #expect(!rendered.contains("subagent_start"))
        #expect(!rendered.contains("reminders_*"))
        #expect(!rendered.contains("bot_memory_"))

        // 开启协作、Artifacts 与 Apple 服务后指令模板恢复对应段落
        bot = bot
            .togglingToolGroup(.collaboration, enabled: true)
            .togglingToolGroup(.artifacts, enabled: true)
            .togglingToolGroup(.appleServices, enabled: true)
            .togglingToolGroup(.memory, enabled: true)
        let withRestored = BotInstructions.render(BotInstructions.defaultTemplate, for: bot)
        #expect(withRestored.contains("bot_message_send"))
        #expect(withRestored.contains("**群聊**"))
        #expect(withRestored.contains("artifact_publish"))
        #expect(withRestored.contains("artifact://<id>"))
        #expect(withRestored.contains("reminders_*"))
        #expect(withRestored.contains("bot_memory_search"))

        // 旧配置里含未知/已移除的 rawValue 时安全忽略，不导致 Bot 解码失败
        let encoded = try JSONEncoder().encode(bot)
        var rawObj = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        rawObj["disabledToolGroups"] = ["reminders", "core", "appleServices", "unknown_future_group"]
        let patchedData = try JSONSerialization.data(withJSONObject: rawObj)
        let decoded = try JSONDecoder().decode(Bot.self, from: patchedData)
        #expect(decoded.disabledToolGroups == [.appleServices])
        #expect(decoded.isToolGroupEnabled(.core))
        #expect(!decoded.isToolGroupEnabled(.appleServices))
    }
}
