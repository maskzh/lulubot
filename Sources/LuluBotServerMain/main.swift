import Foundation
import LuluBotCore
import LuluBotKit
import LuluBotServer

// lulubot-server：常驻后台，托管 BotEngine 并在 ~/.lulubot/server.sock 上服务各客户端
//   lulubot-server [--listen 地址:端口]   启动（--listen 时同时接受远程 App 的 WebSocket 连接）
//   lulubot-server pair                  生成远程配对码
//   lulubot-server tokens                列出已配对设备
//   lulubot-server revoke <id|all>       吊销已配对设备
setvbuf(stdout, nil, _IOLBF, 0)

let arguments = Array(CommandLine.arguments.dropFirst())

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

let auth = ServerAuth(store: BotStore())
switch arguments.first {
case "pair":
    do {
        let code = try auth.createPairingCode()
        print("配对码：\(code)（\(Int(ServerAuth.pairingCodeLifetime / 60)) 分钟内有效，用一次即失效）")
        print("在 LuluBot 设置 → 通用 →「运行时与后台服务」中填入 server 地址与此配对码")
    } catch {
        fail("生成配对码失败：\(error.localizedDescription)")
    }
    exit(0)
case "tokens":
    let formatter = ISO8601DateFormatter()
    for token in auth.tokens { print("\(token.id)  \(token.name)  \(formatter.string(from: token.createdAt))") }
    if auth.tokens.isEmpty { print("暂无已配对设备") }
    exit(0)
case "revoke":
    guard arguments.count > 1 else { fail("用法：lulubot-server revoke <id|all>") }
    do {
        print("已吊销 \(try auth.revoke(id: arguments[1])) 个设备")
    } catch {
        fail("吊销失败：\(error.localizedDescription)")
    }
    exit(0)
case nil, "--listen":
    break
default:
    fail("用法：lulubot-server [--listen 地址:端口] | pair | tokens | revoke <id|all>")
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
