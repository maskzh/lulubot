import Foundation
import LuluBotCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// 客户端类型：App 拉快照、收事件并提供 Mac 系统能力；移动端只拉快照、收事件；工具类（`lulubot mcp`、钩子、`lulubot` CLI）只发请求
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

/// Protocol v10+ 标准错误对象（线格式 `{"code": "...", "message": "..."}`）
public struct RPCError: Codable, Equatable, Sendable {
    /// 默认通用失败错误码
    public static let failedCode = "failed"
    /// 协议版本不匹配错误码
    public static let protocolMismatchCode = "protocol_mismatch"
    /// 未握手错误码
    public static let unauthenticatedCode = "unauthenticated"
    /// 鉴权令牌无效错误码
    public static let unauthorizedCode = "unauthorized"
    /// 事件游标已过期错误码
    public static let cursorExpiredCode = "cursor_expired"
    /// 请求参数不合法错误码
    public static let invalidParamsCode = "invalid_params"
    /// 目标资源不存在错误码
    public static let notFoundCode = "not_found"
    /// 尚未实现的方法错误码
    public static let notImplementedCode = "not_implemented"
    /// 未知方法错误码
    public static let unknownMethodCode = "unknown_method"

    public let code: String
    public let message: String

    public init(code: String = Self.failedCode, message: String) {
        self.code = code
        self.message = message
    }
}

/// 客户端向 lulubot-server 发起的操作（一一对应 `BotEngine` 的公开方法）
public enum EngineRequest: Sendable {
    /// 握手：交换协议版本、构建标识与可选鉴权令牌，客户端据此决定是否替换旧版本 server
    case hello(protocolVersion: Int, build: String, client: ClientKind, token: String? = nil)
    /// 拉全量快照并开始订阅事件
    case snapshot
    /// 从该位置补发事件并订阅
    case resume(EventCursor)
    case refreshBotStates
    /// 重读全部数据并重新判定进行中任务（调试与外部改动后的兜底）
    case reload
    /// 只退出 server 进程（替换新版本时用），herdr-core 与 Bot 照常运行
    case stopServer
    /// 彻底退出：停掉 IM、定时任务与 herdr-core 后退出
    case shutdown

    case updateServerSettings(ServerSettings)
    case updateBot(Bot)
    case deleteBot(Bot, purgeData: Bool = false)
    case resetBotContext(Bot)
    case switchBotAgent(Bot, agent: ExternalAgent)
    case createLead(agent: ExternalAgent)
    case makeLead(Bot)
    case createBot(agent: ExternalAgent)
    case updateAgent(ExternalAgent)
    case removeAgent(ExternalAgent)
    case stopSubagent(name: String)
    /// 查询独立 Tailscale 节点的状态
    case tailnetStatus
    /// 查询 tailnet 上的其他设备
    case tailnetPeers
    /// 独立 Tailscale 节点退出登录
    case tailnetLogout
    /// 在 Mac 上用 Rex 打开指定会话或子 Agent 的会话（`threadId` 缺省为 Bot 主会话；server 转给在线的 App 执行）
    case openInRex(Bot, threadId: String? = nil, subagentName: String? = nil)

    case answerBlocked(threadId: String, text: String)
    case respondToPermission(threadId: String, allow: Bool)
    case submitSurfaceAction(BotSurface, actionName: String, context: [String: A2UIValue]?, data: [String: A2UIValue]?)
    case dismissSurface(BotSurface)

    /// 用户向指定话题发消息；有进行中任务时并入为补充。`sendNow` 为真表示补充要立即发送
    case dispatchUserMessage(threadId: String, prompt: String, displayPrompt: String, segments: [MessageSegment]?, attachments: MessageAttachments = MessageAttachments(), sendNow: Bool? = nil)
    case retryTask(DispatchTask)
    case cancelTask(DispatchTask)
    case stopConversation(threadId: String)

    /// 在指定 Bot 下新建话题，应答 `.thread`（首次应答类型 thread）；`projectId` 不为空时在项目内新建
    case createThread(botId: String, title: String? = nil, targetDir: String? = nil, projectId: String? = nil)
    /// 关闭指定话题，应答 `.thread`（默认话题不可关闭）
    case closeThread(threadId: String)
    /// 重命名指定话题，应答 `.thread`
    case renameThread(threadId: String, title: String)
    /// 重新打开活跃项目中非默认的已关闭话题，应答 `.thread`（已开放时幂等）
    case reopenThread(threadId: String)
    /// 按 (updatedAt desc, id asc) 分页列出项目已关闭话题，应答 `.closedThreads`
    case listClosedThreads(projectId: String, cursor: String? = nil, limit: Int? = nil)

    /// 新建项目，应答 `.project`；`newLead` 同步新建项目负责人，与 `leadBotId` 互斥
    case createProject(name: String, dir: String? = nil, leadBotId: String? = nil, newLead: NewProjectLead? = nil)
    /// 更新项目元数据，应答 `.project`
    case updateProject(projectId: String, name: String? = nil, dir: String? = nil, leadBotId: String? = nil)
    /// 邀请长期角色加入项目，应答 `.project`
    case inviteProjectMember(projectId: String, botId: String)
    /// 移除项目受邀成员，应答 `.project`
    case removeProjectMember(projectId: String, botId: String)
    /// 归档项目：`confirm` 为空 / false 时只返回阻塞项与 `needsConfirm`，true 时执行安全归档，应答 `.project`
    case archiveProject(projectId: String, confirm: Bool? = nil)
    /// 完整删除项目（未归档的先归档；服务端级联清理会话、看板、角色 Bot 与项目数据，不可恢复）
    case deleteProject(projectId: String)

    /// 设置话题的置顶状态（置顶状态仍落盘在 Bot 上，协议按话题寻址）
    case setConversationPinned(threadId: String, pinned: Bool)
    /// 将指定话题的已读游标单调推进到 `at`（并清理对应系统通知）
    case markRead(threadId: String, at: Date)
    /// 将指定话题手动标为未读（回退游标到最新一条可计未读事件之前）
    case markUnread(threadId: String)

    case runScheduleNow(BotSchedule)
    case toggleScheduleEnabled(BotSchedule)
    case deleteSchedule(BotSchedule)

    case updateIMChannel(IMChannelConfig, bot: Bot)
    case removeIMChannel(id: String, bot: Bot)
    case testIMConnection(IMChannelConfig)

    /// lulubot-mcp 启动时识别调用方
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
    /// 读取更早的话题历史：beforeTaskId 为当前最早已加载任务（nil 表示从最新一页开始）
    case taskHistory(threadId: String, beforeTaskId: String?, limit: Int)
    /// 按关键词搜索话题消息（含历史话题归档），按话题聚合返回命中消息；projectsOnly 为 true 时只搜项目会话，默认只搜单聊与群聊
    case searchMessages(query: String, threadId: String? = nil, limit: Int? = nil, projectsOnly: Bool = false)
    /// 语音转文字：16kHz 单声道 16-bit PCM WAV（`WAVAudio`），应答 `.text`
    case transcribeAudio(Data)
    /// 查询密钥状态（按名字，只返回是否已配置与来源，永不返回明文）
    case secretStatus(name: String)
    /// 设置或清除（value 为 nil 或空串）密钥，应答 `.secretStatus`
    case setSecret(name: String, value: String?)
    /// 上报客户端前后台活跃状态与当前聚焦会话 ID（用于 Bark 智能抑制）
    case updateClientPresence(platform: String, isActive: Bool, focusedConversationId: String?)
    /// 发送一条 Bark 测试推送（url / encryptionKey 为 nil 时分别回退已保存配置）
    case testBarkPush(url: String? = nil, encryptionKey: String? = nil)
    /// 删除指定制品
    case deleteArtifact(id: String)
    /// 保存网页制品指定版本的封面 JPEG（静默上传，先写先赢）
    case saveArtifactCover(id: String, version: Int, data: Data)
}

/// lulubot-server 对请求的应答
public enum EngineReply: Sendable {
    case ok
    case hello(protocolVersion: Int, build: String)
    case snapshot(EngineSnapshot, cursor: EventCursor)
    case fileChunk(Data, totalSize: Int)
    case bot(Bot)
    case thread(BotThread)
    /// 项目管理操作应答（含归档预检阻塞项与归档结果）
    case project(ProjectResult)
    /// 项目已关闭话题分页应答（当前页与下一页游标）
    case closedThreads([BotThread], nextCursor: String?)
    case imTest(IMTestResult)
    /// 未识别出调用方时为 nil（如用户在 Bot 工作区之外自己运行 Agent）
    case mcpSession(MCPSession?)
    case text(String)
    case tailnetStatus(TailnetStatus)
    /// tailnet 上的其他设备列表
    case tailnetPeers([TailnetPeer])
    /// 更早的历史任务分页（含随任务归档的卡片）
    case taskHistory(TaskHistoryPage)
    /// 会话消息搜索结果（按会话聚合）
    case searchMessages(SearchMessagesPage)
    /// 密钥状态（按名字，不含明文）
    case secretStatus(SecretStatus)
    case failure(String)
}

/// 客户端 → server 的一帧（Protocol v10：`{"id": ..., "method": "...", "params": {...}}`）
public struct ClientFrame: Sendable {
    public let id: Int
    public let request: EngineRequest

    public init(id: Int, request: EngineRequest) {
        self.id = id
        self.request = request
    }
}

/// server → 客户端的一帧：请求应答、广播事件，或请 App 执行 Mac 系统能力（以 `macResult` 回传）
public enum ServerFrame: Sendable {
    case reply(id: Int, EngineReply)
    case event(EngineEvent, seq: Int)
    case invoke(SystemActionRequest)
}

/// 客户端入站帧解码结果：已知帧直接交付，未知事件静默降级但保留 `seq` 推进游标
public enum InboundServerFrame: Sendable {
    case frame(ServerFrame)
    case unknownEvent(name: String, seq: Int?)
}

public enum EngineProtocol {
    /// 协议版本：Protocol v16 为按话题寻址的跨语言显式 JSON-RPC 风格线协议
    public static let version = 16

    /// 每个会话推给客户端的最近消息条数（更早的客户端从不显示，不推）
    public static let historyLimitPerConversation = 50

    /// 每次「加载更早」请求的历史任务条数
    public static let historyPageSize = 50

    /// 远程 WebSocket 的默认端口
    public static let defaultPort = 7788

    /// 构造遵循 Protocol v10 规范（RFC3339 时间 + Base64 二进制 + 键名排序）的 JSON 编码器
    public static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(RFC3339DateCodec.format(date))
        }
        encoder.dataEncodingStrategy = .base64
        return encoder
    }

    /// 构造遵循 Protocol v10 规范（兼容有无亚秒的 RFC3339 时间 + Base64 二进制）的 JSON 解码器
    public static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let raw = try container.decode(String.self)
            guard let date = RFC3339DateCodec.parse(raw) else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "无效的 RFC3339 时间字符串：\(raw)")
            }
            return date
        }
        decoder.dataDecodingStrategy = .base64
        return decoder
    }

    /// 按 Protocol v10 编码任意消息
    public static func encode<T: Encodable>(_ value: T) throws -> Data {
        try makeEncoder().encode(value)
    }

    /// 按 Protocol v10 解码任意消息
    public static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try makeDecoder().decode(type, from: data)
    }

    /// 解码服务端入站帧（对不认识的 `event` 静默返回 `.unknownEvent` 而不抛错）
    public static func decodeServerFrame(from data: Data) throws -> InboundServerFrame {
        try makeDecoder().decode(InboundServerFrame.self, from: data)
    }

    /// 本机 unix socket 路径（`~/.lulubot/run/server.sock`，随 `LULUBOT_HOME` 隔离）
    public static func socketURL(store: BotStore = BotStore()) -> URL {
        store.runDirURL.appendingPathComponent("server.sock")
    }

    /// server 日志路径
    public static func logURL(store: BotStore = BotStore()) -> URL {
        store.logsDirURL.appendingPathComponent("server.log")
    }

    /// 单 Go 二进制 `lulubot` 在 `.app` 包中的相对路径
    public static let bundledBinaryRelativePath = "Contents/Helpers/lulubot"
    /// 开发态指定 Go 服务端二进制路径的环境变量名
    public static let serverBinaryEnvName = "LULUBOT_SERVER_BIN"
    /// 单 Go 二进制文件名
    public static let serverBinaryName = "lulubot"
    /// 拉起后台服务时的子命令名
    public static let serverSubcommand = "server"

    /// 可执行文件的构建标识（文件大小 + 修改时间秒）：升级后变化，客户端据此替换仍在运行的旧版本 server
    public static func buildId(of url: URL) -> String {
        let resolved = url.resolvingSymlinksInPath().path
        var st = stat()
        if stat(resolved, &st) == 0 {
            #if canImport(Darwin)
            return "\(st.st_size)-\(st.st_mtimespec.tv_sec)"
            #else
            return "\(st.st_size)-\(st.st_mtim.tv_sec)"
            #endif
        }
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: resolved),
              let size = attributes[.size] as? Int,
              let modified = attributes[.modificationDate] as? Date else { return "unknown" }
        return "\(size)-\(Int(modified.timeIntervalSince1970))"
    }

    /// 解析本机单二进制 `lulubot` 路径：
    /// 优先 `.app` 内置 `Contents/Helpers/lulubot`；开发态若不存在，兼容查找环境变量 `LULUBOT_SERVER_BIN` 或同级构建目录里的 `lulubot`
    public static func bundledServerURL(
        bundleURL: URL = Bundle.main.bundleURL,
        executableURL: URL? = Bundle.main.executableURL,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default
    ) -> URL? {
        if bundleURL.pathExtension == "app" {
            let bundled = bundleURL.appendingPathComponent(bundledBinaryRelativePath)
            if fileManager.isExecutableFile(atPath: bundled.path) {
                return bundled
            }
        } else if let executableURL {
            // 兼容非 Bundle.main 场景：从 Contents/MacOS/LuluBot 推导 Contents/Helpers/lulubot
            let macOSDir = executableURL.deletingLastPathComponent()
            if macOSDir.lastPathComponent == "MacOS" {
                let helper = macOSDir
                    .deletingLastPathComponent()
                    .appendingPathComponent("Helpers")
                    .appendingPathComponent(serverBinaryName)
                if fileManager.isExecutableFile(atPath: helper.path) {
                    return helper
                }
            }
        }
        if let raw = environment[serverBinaryEnvName]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            let envURL = URL(fileURLWithPath: raw)
            if fileManager.isExecutableFile(atPath: envURL.path) {
                return envURL
            }
        }
        if let sibling = executableURL?.deletingLastPathComponent().appendingPathComponent(serverBinaryName),
           fileManager.isExecutableFile(atPath: sibling.path) {
            return sibling
        }
        if bundleURL.pathExtension == "app" {
            return bundleURL.appendingPathComponent(bundledBinaryRelativePath)
        }
        return executableURL?.deletingLastPathComponent().appendingPathComponent(serverBinaryName)
    }
}
