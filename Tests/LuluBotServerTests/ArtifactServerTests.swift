import Foundation
import LuluBotCore
import LuluBotKit
@testable import LuluBotServer
import Testing

@Suite("Artifacts HTTP 沙箱托管与 MCP 工具组过滤")
struct ArtifactServerTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lulubot-artifact-server-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 向本机回环 HTTP 端口发原始 HTTP/1.1 请求并返回状态码、小写响应头与正文
    private func httpGet(port: Int, path: String) throws -> (status: Int, headers: [String: String], body: String) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: "socket", code: Int(errno)) }
        defer { close(fd) }

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connectResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connectResult == 0 else { throw NSError(domain: "connect", code: Int(errno)) }

        let request = "GET \(path) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nConnection: close\r\n\r\n"
        _ = request.withCString { send(fd, $0, strlen($0), 0) }

        var raw = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = recv(fd, &buffer, buffer.count, 0)
            if n <= 0 { break }
            raw.append(contentsOf: buffer[0..<n])
        }

        let text = String(decoding: raw, as: UTF8.self)
        let parts = text.components(separatedBy: "\r\n\r\n")
        let headerBlock = parts.first ?? ""
        let body = parts.dropFirst().joined(separator: "\r\n\r\n")
        let headerLines = headerBlock.components(separatedBy: "\r\n")
        let statusCode = Int(headerLines.first?.split(separator: " ").dropFirst().first ?? "0") ?? 0
        var headers: [String: String] = [:]
        for line in headerLines.dropFirst() {
            let kv = line.split(separator: ":", maxSplits: 1)
            if kv.count == 2 {
                headers[kv[0].trimmingCharacters(in: .whitespaces).lowercased()] = kv[1].trimmingCharacters(in: .whitespaces)
            }
        }
        return (statusCode, headers, body)
    }

    @Test("同端口 HTTP 服务正确返回 301 重定向、200 沙箱 CSP、历史版本、404 与非 /a/ 路径 426")
    func servesSandboxedArtifactsOverHTTP() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ArtifactStore(rootURL: root)
        try store.publish(id: "demo", title: "Demo v1", html: "<h1>hello v1</h1>", files: ["app.js": "console.log(1)"])
        try store.publish(id: "demo", title: "Demo v2", html: "<h1>hello v2</h1>")

        let channel = try EngineListener.bindWebSocket(
            host: "127.0.0.1",
            port: 0,
            artifactStore: store,
            onAccept: { _ in }
        )
        defer { try? channel.close().wait() }
        let port = try #require(channel.localAddress?.port)

        // 缺少尾斜杠 -> 301 规范化
        let redirect = try httpGet(port: port, path: "/a/demo")
        #expect(redirect.status == 301)
        #expect(redirect.headers["location"] == "/a/demo/")

        // 最新版本 -> 200 + 严格沙箱 CSP（无 allow-same-origin、禁止 connect-src）
        let latest = try httpGet(port: port, path: "/a/demo/")
        #expect(latest.status == 200)
        #expect(latest.body == "<h1>hello v2</h1>")
        let csp = try #require(latest.headers["content-security-policy"])
        #expect(csp.contains("sandbox"))
        #expect(!csp.contains("allow-same-origin"))
        #expect(csp.contains("connect-src 'none'"))
        #expect(latest.headers["x-content-type-options"] == "nosniff")

        // 历史版本与静态资源
        let v1 = try httpGet(port: port, path: "/a/demo/v1/")
        #expect(v1.status == 200)
        #expect(v1.body == "<h1>hello v1</h1>")

        let asset = try httpGet(port: port, path: "/a/demo/v1/app.js")
        #expect(asset.status == 200)
        #expect(asset.headers["content-type"] == "application/javascript; charset=utf-8")
        #expect(asset.body == "console.log(1)")

        // 不存在 -> 404；路径穿越 -> 400；非 /a/ 路径保持 426
        #expect(try httpGet(port: port, path: "/a/missing/").status == 404)
        #expect(try httpGet(port: port, path: "/a/demo/..%2Fmeta.json").status == 400)
        #expect(try httpGet(port: port, path: "/v1").status == 426)
    }

    @Test("MCPToolbox 完整支持 Artifacts 四个工具并按 Bot 级别禁用非核心工具组")
    func mcpArtifactsAndToolGroupFiltering() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let botStore = BotStore(rootURL: root)
        let dispatcher = BotDispatcher(store: botStore)
        let fullBot = Bot(name: "全能助手", agentId: "claude-code", workspacePath: root.appendingPathComponent("ws1").path)
        let toolbox = MCPToolbox(
            caller: fullBot,
            dispatcher: dispatcher,
            agentIds: ["claude-code"],
            artifactBaseURL: "http://127.0.0.1:7788",
            invokeMac: { _ in "" }
        )

        let pubOut = try await toolbox.call(
            "publish_artifact",
            arguments: #"{"id":"chart-1","title":"销售看板","html":"<h1>Dashboard</h1>"}"#
        )
        #expect(pubOut.contains("artifact://chart-1"))
        #expect(pubOut.contains("http://127.0.0.1:7788/a/chart-1/"))

        let listOut = try await toolbox.call("list_artifacts", arguments: "{}")
        #expect(listOut.contains("chart-1"))
        #expect(listOut.contains("销售看板"))

        let readOut = try await toolbox.call("read_artifact", arguments: #"{"id":"chart-1"}"#)
        #expect(readOut.contains("<h1>Dashboard</h1>"))

        let delOut = try await toolbox.call("delete_artifact", arguments: #"{"id":"chart-1"}"#)
        #expect(delOut.contains("已删除"))

        // Bot 级禁用可选工具组：tools/list 裁剪，核心 reply 仍在，直接调用被禁用工具明确报错
        let minimalBot = fullBot
            .togglingToolGroup(.artifacts, enabled: false)
            .togglingToolGroup(.cards, enabled: false)
            .togglingToolGroup(.appleServices, enabled: false)
        let restricted = MCPToolbox(
            caller: minimalBot,
            dispatcher: dispatcher,
            agentIds: ["claude-code"],
            invokeMac: { _ in "" }
        )
        let exposedNames = Set(restricted.tools.map(\.name))
        #expect(exposedNames.contains("reply"))
        #expect(exposedNames.contains("post"))
        #expect(!exposedNames.contains("publish_artifact"))
        #expect(!exposedNames.contains("render_card"))
        #expect(!exposedNames.contains("reminders_list"))
        #expect(!exposedNames.contains("calendar_list_events"))
        #expect(!exposedNames.contains("notes_search"))
        #expect(!exposedNames.contains("shortcuts_list"))
        #expect(!exposedNames.contains("clipboard_read"))
        #expect(!exposedNames.contains("system_open"))

        await #expect(throws: Error.self) {
            _ = try await restricted.call("publish_artifact", arguments: #"{"title":"x","html":"<p>x</p>"}"#)
        }
        await #expect(throws: Error.self) {
            _ = try await restricted.call("reminders_list", arguments: "{}")
        }
    }
}
