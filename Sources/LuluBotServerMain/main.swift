import Foundation
import LuluBotCore
import LuluBotKit
import LuluBotServer

// lulubot-server：常驻后台，托管 BotEngine 并在 ~/.lulubot/server.sock 上服务各客户端
//   lulubot-server [--listen 地址:端口]   启动（--listen 时同时接受远程 App 的 WebSocket 连接）
// --listen 不鉴权，只绑定私网（如 Tailscale）地址
setvbuf(stdout, nil, _IOLBF, 0)

let arguments = Array(CommandLine.arguments.dropFirst())

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

guard arguments.isEmpty || arguments.first == "--listen" else {
    fail("用法：lulubot-server [--listen 地址:端口]")
}

var listenAddress: (host: String, port: Int)?
if let index = arguments.firstIndex(of: "--listen") {
    guard index + 1 < arguments.count,
          case .webSocket(let host, let port) = EngineEndpoint.webSocket(parsing: arguments[index + 1], defaultPort: EngineProtocol.defaultPort) else {
        fail("--listen 需要 地址:端口，如 100.64.0.1:\(EngineProtocol.defaultPort)")
    }
    listenAddress = (host, port)
}

let engine = BotEngine()
let executableURL = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
let server = EngineServer(
    engine: engine,
    socketURL: EngineProtocol.socketURL(store: engine.store),
    build: EngineProtocol.buildId(of: executableURL),
    listenAddress: listenAddress
)

// 收到 SIGTERM（注销、手动结束、systemctl stop）时先停下事件跟随与定时循环再退出
signal(SIGTERM, SIG_IGN)
let termination = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
termination.setEventHandler {
    MainActor.assumeIsolated { engine.stop() }
    exit(0)
}
termination.resume()

do {
    try server.start()
    print("lulubot-server 已启动（\(EngineProtocol.socketURL(store: engine.store).path)）")
    if let listenAddress { print("远程连接：ws://\(listenAddress.host):\(listenAddress.port)\(EngineEndpoint.webSocketPath)") }
} catch {
    print("lulubot-server 启动失败：\(error.localizedDescription)")
    exit(1)
}
dispatchMain()
