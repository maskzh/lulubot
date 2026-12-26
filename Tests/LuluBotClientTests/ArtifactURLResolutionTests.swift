import Foundation
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import LuluBotKit
import Testing

@MainActor
@Suite("生成内容跨端 HTTP 地址解析与 Artifact 链接/主题色/卡片行")
struct ArtifactURLResolutionTests {
    @Test("本地 Mac、远程直连与 iOS 内置 Tailscale 隧道均解析出正确可访问地址")
    func resolvesLocalRemoteAndTunnelURLs() {
        let ref = ArtifactReference(id: "calc-1", version: 2)

        // 本机 unix socket -> 127.0.0.1:7788
        let local = EngineSession.resolveGeneratedContentURL(
            endpoint: .unix(path: "/tmp/server.sock"),
            reference: ref,
            tunnel: nil
        )
        #expect(local?.absoluteString == "http://127.0.0.1:\(EngineProtocol.defaultPort)/generated-content/calc-1/v2/")

        // 远程明文 WS -> http://host:port
        let ws = EngineSession.resolveGeneratedContentURL(
            endpoint: .webSocket(host: "10.0.0.2", port: 8899),
            reference: ref,
            tunnel: nil
        )
        #expect(ws?.absoluteString == "http://10.0.0.2:8899/generated-content/calc-1/v2/")

        // 远程 Tailnet WSS + 无内置隧道 -> https://host/generated-content/...
        let wss = EngineSession.resolveGeneratedContentURL(
            endpoint: .secureWebSocket(host: "macbook.ts.net", port: 443),
            reference: ref,
            tunnel: nil
        )
        #expect(wss?.absoluteString == "https://macbook.ts.net/generated-content/calc-1/v2/")

        // iOS 内置 Tailscale 隧道开启 -> 走本机回环转发口 http://127.0.0.1:<localPort>/generated-content/...
        let tunneled = EngineSession.resolveGeneratedContentURL(
            endpoint: .secureWebSocket(host: "macbook.ts.net", port: 443),
            reference: ref,
            tunnel: { host, port, secure in
                host == "macbook.ts.net" && port == 443 && secure ? 54321 : nil
            }
        )
        #expect(tunneled?.absoluteString == "http://127.0.0.1:54321/generated-content/calc-1/v2/")
    }

    @Test("解析网页背景 CSS 颜色判定明暗主题，并忽略完全透明背景")
    func parsesPageThemeColor() {
        let dark = ArtifactPageTheme.parseCSSColor("rgb(15, 23, 42)")
        #expect(dark?.isDark == true)
        let light = ArtifactPageTheme.parseCSSColor("rgb(248, 250, 252)")
        #expect(light?.isDark == false)
        #expect(ArtifactPageTheme.parseCSSColor("rgba(0, 0, 0, 0)") == nil)
    }

    @Test("回复正文含 artifact:// 链接时自动生成原生 Artifact 卡片行")
    func generatesArtifactCardRowInTranscript() {
        var task = DispatchTask(
            id: "t-art", botId: "a", botName: "Lulu", prompt: "做个计算器", threadId: "a",  createdAt: Date(timeIntervalSince1970: 100)
        )
        task.status = .completed
        task.reply = TaskReply(
            text: "做好了 👉 [复利计算器](artifact://compound-calc)",
            createdAt: Date(timeIntervalSince1970: 101)
        )
        let model = BotConversationModel(botId: "a", fileExists: { _ in true }, showsReplyActions: true)
        model.update(tasks: [task])
        let artifactRow = model.displayRows.first {
            if case .replyArtifacts = $0.kind { return true }
            return false
        }
        #expect(artifactRow != nil)
        if case .replyArtifacts(_, let items)? = artifactRow?.kind {
            #expect(items.map(\.title) == ["复利计算器"])
        }
    }
}
