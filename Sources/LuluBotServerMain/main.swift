import Foundation
import LuluBotCore
import LuluBotKit
import LuluBotServer

// lulubot-server：常驻后台，托管 BotEngine 并在 ~/.lulubot/server.sock 上服务各客户端
setvbuf(stdout, nil, _IOLBF, 0)

let engine = BotEngine()
let executableURL = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
let server = EngineServer(
    engine: engine,
    socketURL: EngineProtocol.socketURL(store: engine.store),
    build: EngineProtocol.buildId(of: executableURL)
)

// lulubot-mcp 在其他进程中写入任务或 Bot 时同步刷新
DistributedNotificationCenter.default().addObserver(
    forName: Notification.Name(BotStore.changedNotificationName), object: nil, queue: .main
) { _ in
    MainActor.assumeIsolated { engine.storeDidChange() }
}
// 钩子上报 Bot 实时过程活动
DistributedNotificationCenter.default().addObserver(
    forName: Notification.Name(BotActivityBridge.changedNotificationName), object: nil, queue: .main
) { notification in
    let botId = notification.object as? String
    MainActor.assumeIsolated { engine.activityDidChange(botId: botId) }
}

// 收到 SIGTERM（注销、手动结束）时先停下事件跟随与定时循环再退出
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
} catch {
    print("lulubot-server 启动失败：\(error.localizedDescription)")
    exit(1)
}
dispatchMain()
