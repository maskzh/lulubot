import Foundation
import LuluBotCore
import LuluBotIM

/// 客户端类型：App 拉快照、收事件并提供 Mac 系统能力；移动端只拉快照、收事件；工具类（lulubot-mcp、钩子、lulubot CLI）只发请求
public enum ClientKind: String, Codable, Sendable {
    case app
    case mobile
    case tool

    /// 是否拉快照并订阅事件
    public var subscribes: Bool { self != .tool }
}

/// 事件流位置：epoch 标识 server 进程，seq 为事件序号
public struct EventCursor: Codable, Equatable, Sendable {
    public let epoch: String
    public let seq: Int

    public init(epoch: String, seq: Int) {
        self.epoch = epoch
        self.seq = seq
    }
}

/// lulubot-mcp 识别出的调用方 Bot 及其可用工具
public struct MCPSession: Codable, Sendable {
    public let caller: Bot
    public let instructions: String
    /// MCP `tools/list` 返回的 tools 数组（JSON 文本）
    public let tools: String

    public init(caller: Bot, instructions: String, tools: String) {
        self.caller = caller
        self.instructions = instructions
        self.tools = tools
    }
}

/// 客户端向 lulubot-server 发起的操作（一一对应 `BotEngine` 的公开方法）
public enum EngineRequest: Codable, Sendable {
    /// 握手：交换协议版本与构建标识，客户端据此决定是否替换旧版本 server
    case hello(protocolVersion: Int, build: String, client: ClientKind)
    /// 拉全量快照并开始订阅事件
    case snapshot
    /// 从该位置补发事件并订阅
    case resume(EventCursor)
    case refreshBotStates
    /// 重读全部数据并重新判定进行中任务（调试与外部改动后的兜底）
    case reload
    /// 只退出 server 进程（替换新版本时用），herdr-core 与 Bot 照常运行
    case stopServer
    /// 彻底退出：停掉 IM、定时任务与 herdr-core 后退出（菜单栏「退出鹿鹿」）
    case shutdown

    case updateFeatureSettings(FeatureSettings)
    case updateBot(Bot)
    case deleteBot(Bot)
    case resetBotContext(Bot)
    case switchBotAgent(Bot, agent: ExternalAgent)
    case createLead(agent: ExternalAgent)
    case makeLead(Bot)
    case createBot(agent: ExternalAgent)
    case updateAgent(ExternalAgent)
    case removeAgent(ExternalAgent)
    case stopSubagent(name: String)
    /// 查询独立 Tailscale 节点的状态（应答 `.tailnetStatus`；只有新版客户端会问，不走广播以免旧客户端解码失败）
    case tailnetStatus
    /// 独立 Tailscale 节点退出登录（应答 `.ok`）
    case tailnetLogout
    /// 在 Mac 上用 Rex 打开 Bot 或它的子 Agent 的会话（server 转给在线的 App 执行）
    case openInRex(Bot, subagentName: String?)

    case answerBlocked(Bot, text: String)
    case respondToPermission(Bot, allow: Bool)
    case submitSurfaceAction(BotSurface, actionName: String, context: [String: A2UIValue]?, data: [String: A2UIValue]?)
    case dismissSurface(BotSurface)

    /// 用户发消息；有进行中任务时并入为补充。`sendNow` 为真表示补充要立即发送（单聊；旧 JSON 没有该字段）
    case dispatchUserMessage(Bot, prompt: String, displayPrompt: String, segments: [MessageSegment]?, attachments: MessageAttachments = MessageAttachments(), sendNow: Bool? = nil)
    case retryTask(DispatchTask)
    case cancelTask(DispatchTask)
    case stopConversation(String)

    case arrangeRail([String])
    /// 将指定会话的已读游标单调推进到 `at`（并清理对应系统通知）
    case markRead(conversationId: String, at: Date)
    /// 将指定会话手动标为未读（回退游标到最新一条可计未读事件之前）
    case markUnread(conversationId: String)
    case createGroup(name: String, memberIds: [String])
    case deleteGroup(BotGroup)
    case renameGroup(BotGroup, name: String)
    case removeMember(Bot, group: BotGroup)
    case postGroupMessage(groupId: String, prompt: String, segments: [MessageSegment]?, attachments: MessageAttachments = MessageAttachments())

    case runScheduleNow(BotSchedule)
    case toggleScheduleEnabled(BotSchedule)
    case deleteSchedule(BotSchedule)

    case updateIMChannel(IMChannelConfig, bot: Bot)
    case removeIMChannel(id: String, bot: Bot)
    case testIMConnection(IMChannelConfig)

    /// lulubot-mcp 启动时识别调用方：优先按 botId，否则按父进程链上的工作目录匹配 Bot 工作区；
    /// sessionKey 为所在会话的终端名，定时任务后台会话按白名单开放工具
    case mcpSession(botId: String?, cwds: [String], sessionKey: String?)
    /// 以该 Bot 的身份执行一个 MCP 工具（arguments 为 JSON 对象文本），应答 `.text`
    case mcpCall(botId: String, sessionKey: String?, tool: String, arguments: String)
    /// Agent 生命周期钩子上报（payload 为钩子 stdin 原文，sessionKey 为该终端的会话键）
    case hook(botId: String, sessionKey: String?, payload: Data)
    /// Claude Code statusLine 用量上报（payload 为 statusLine stdin JSON 原文）
    case statusLine(botId: String, sessionKey: String?, payload: Data)
    /// 主动刷新指定 Bot 的外部 Agent 用量（仅 agy 执行外部查询，其余直接忽略）
    case refreshBotUsage(botId: String)
    /// App 回传 server 转来的 Mac 系统能力调用结果
    case macResult(SystemActionResponse)

    /// 分块读文件
    case readFile(path: String, offset: Int, length: Int)
    /// 分块上传文件，最后一块应答路径
    case uploadFile(uploadId: String, name: String, offset: Int, data: Data, isLast: Bool)
    /// 读取更早的会话历史：beforeTaskId 为当前最早已加载任务（nil 表示从最新一页开始）
    case taskHistory(conversationId: String, beforeTaskId: String?, limit: Int)
    /// 语音转文字：16kHz 单声道 16-bit PCM WAV（`WAVAudio`），应答 `.text`（识别出的文字）；只有新版客户端会发
    case transcribeAudio(Data)
    /// 查询密钥状态（按名字，只返回是否已配置与来源，永不返回明文）；只有新版客户端会发
    case secretStatus(name: String)
    /// 设置或清除（value 为 nil 或空串）密钥，应答 `.secretStatus`；只有新版客户端会发
    case setSecret(name: String, value: String?)
}

/// lulubot-server 对请求的应答
public enum EngineReply: Codable, Sendable {
    case ok
    case hello(protocolVersion: Int, build: String)
    case snapshot(EngineSnapshot, cursor: EventCursor)
    case fileChunk(Data, totalSize: Int)
    case bot(Bot)
    case group(BotGroup)
    case imTest(IMTestResult)
    /// 未识别出调用方时为 nil（如用户在 Bot 工作区之外自己运行 Agent）
    case mcpSession(MCPSession?)
    case text(String)
    case tailnetStatus(TailnetStatus)
    /// 更早的历史任务分页（含随任务归档的卡片）
    case taskHistory(TaskHistoryPage)
    /// 密钥状态（按名字，不含明文）
    case secretStatus(SecretStatus)
    case failure(String)
}

/// 客户端 → server 的一帧
public struct ClientFrame: Codable, Sendable {
    public let id: Int
    public let request: EngineRequest

    public init(id: Int, request: EngineRequest) {
        self.id = id
        self.request = request
    }
}

/// server → 客户端的一帧：请求应答、广播事件，或请 App 执行 Mac 系统能力（以 `macResult` 回传）
public enum ServerFrame: Codable, Sendable {
    case reply(id: Int, EngineReply)
    case event(EngineEvent, seq: Int)
    case invoke(SystemActionRequest)
}

public enum EngineProtocol {
    /// 协议版本：不兼容的变更时递增，版本不一致的连接直接拒绝
    public static let version = 8

    /// 每个会话推给客户端的最近消息条数（更早的客户端从不显示，不推）
    public static let historyLimitPerConversation = 50

    /// 每次「加载更早」请求的历史任务条数
    public static let historyPageSize = 50

    /// 远程 WebSocket 的默认端口
    public static let defaultPort = 7788

    /// 本机 unix socket 路径（`~/.lulubot/run/server.sock`，随 `LULUBOT_HOME` 隔离）
    public static func socketURL(store: BotStore = BotStore()) -> URL {
        store.runDirURL.appendingPathComponent("server.sock")
    }

    /// server 日志路径
    public static func logURL(store: BotStore = BotStore()) -> URL {
        store.logsDirURL.appendingPathComponent("server.log")
    }

    /// 可执行文件的构建标识（文件大小 + 修改时间）：升级后变化，客户端据此替换仍在运行的旧版本 server
    public static func buildId(of url: URL) -> String {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? Int,
              let modified = attributes[.modificationDate] as? Date else { return "unknown" }
        return "\(size)-\(Int(modified.timeIntervalSince1970))"
    }

    /// 与 App 同目录的 server 可执行文件（App 包内为 `Contents/MacOS/lulubot-server`，开发态为构建产物目录）
    public static func bundledServerURL(executableURL: URL? = Bundle.main.executableURL) -> URL? {
        executableURL?.deletingLastPathComponent().appendingPathComponent("lulubot-server")
    }
}
