import Foundation
import LuluBotCore

// MARK: - ClientFrame 编解码

extension ClientFrame: Codable {
    private enum CodingKeys: String, CodingKey {
        case id
        case method
        case params
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let id = try c.decode(Int.self, forKey: .id)
        let request = try EngineRequest.decodePayload(from: c, methodKey: .method, paramsKey: .params)
        self.init(id: id, request: request)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try request.encodePayload(into: &c, methodKey: .method, paramsKey: .params)
    }
}

// MARK: - EngineRequest 编解码

extension EngineRequest: Codable {
    private enum EnvelopeKey: String, CodingKey {
        case method
        case params
    }

    /// 全部请求方法名（与 Protocol v10 规范一一对应）
    private enum MethodName: String {
        case hello
        case snapshot
        case resume
        case refreshBotStates
        case reload
        case stopServer
        case shutdown
        case updateServerSettings
        case updateBot
        case deleteBot
        case resetBotContext
        case switchBotAgent
        case createLead
        case makeLead
        case createBot
        case updateAgent
        case removeAgent
        case stopSubagent
        case tailnetStatus
        case tailnetPeers
        case tailnetLogout
        case openInRex
        case answerBlocked
        case respondToPermission
        case submitSurfaceAction
        case dismissSurface
        case dispatchUserMessage
        case retryTask
        case cancelTask
        case stopConversation
        case setConversationPinned
        case markRead
        case markUnread
        case createThread
        case closeThread
        case renameThread
        case reopenThread
        case listClosedThreads
        case createProject
        case updateProject
        case inviteProjectMember
        case removeProjectMember
        case archiveProject
        case deleteProject
        case runScheduleNow
        case toggleScheduleEnabled
        case deleteSchedule
        case updateIMChannel
        case removeIMChannel
        case testIMConnection
        case mcpSession
        case mcpCall
        case hook
        case statusLine
        case refreshBotUsage
        case macResult
        case readFile
        case uploadFile
        case taskHistory
        case searchMessages
        case transcribeAudio
        case secretStatus
        case setSecret
        case updateClientPresence
        case testBarkPush
        case deleteArtifact
        case saveArtifactCover
    }

    private enum ParamKey: String, CodingKey {
        case protocolVersion
        case build
        case client
        case token
        case epoch
        case seq
        case settings
        case bot
        case agent
        case name
        case subagentName
        case text
        case allow
        case surface
        case actionName
        case context
        case data
        case prompt
        case displayPrompt
        case segments
        case attachments
        case sendNow
        case task
        case threadId
        case title
        case targetDir
        case projectId
        case dir
        case leadBotId
        case newLead
        case confirm
        case pinned
        case at
        case schedule
        case config
        case id
        case botId
        case cwds
        case sessionKey
        case tool
        case arguments
        case payload
        case ok
        case output
        case path
        case offset
        case length
        case uploadId
        case isLast
        case beforeTaskId
        case cursor
        case limit
        case query
        case projectsOnly
        case audio
        case value
        case platform
        case isActive
        case focusedConversationId
        case url
        case encryptionKey
        case purgeData
        case version
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: EnvelopeKey.self)
        self = try Self.decodePayload(from: c, methodKey: .method, paramsKey: .params)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: EnvelopeKey.self)
        try encodePayload(into: &c, methodKey: .method, paramsKey: .params)
    }

    /// 编码 `method` 与扁平 `params` 对象（无参方法输出 `{}`）
    func encodePayload<K: CodingKey>(
        into container: inout KeyedEncodingContainer<K>,
        methodKey: K,
        paramsKey: K
    ) throws {
        func begin(_ method: MethodName) throws -> KeyedEncodingContainer<ParamKey> {
            try container.encode(method.rawValue, forKey: methodKey)
            return container.nestedContainer(keyedBy: ParamKey.self, forKey: paramsKey)
        }

        switch self {
        case .hello(let protocolVersion, let build, let client, let token):
            var p = try begin(.hello)
            try p.encode(protocolVersion, forKey: .protocolVersion)
            try p.encode(build, forKey: .build)
            try p.encode(client, forKey: .client)
            try p.encodeIfPresent(token, forKey: .token)
        case .snapshot:
            _ = try begin(.snapshot)
        case .resume(let cursor):
            var p = try begin(.resume)
            try p.encode(cursor.epoch, forKey: .epoch)
            try p.encode(cursor.seq, forKey: .seq)
        case .refreshBotStates:
            _ = try begin(.refreshBotStates)
        case .reload:
            _ = try begin(.reload)
        case .stopServer:
            _ = try begin(.stopServer)
        case .shutdown:
            _ = try begin(.shutdown)
        case .updateServerSettings(let settings):
            var p = try begin(.updateServerSettings)
            try p.encode(settings, forKey: .settings)
        case .updateBot(let bot):
            var p = try begin(.updateBot)
            try p.encode(bot, forKey: .bot)
        case .deleteBot(let bot, let purgeData):
            var p = try begin(.deleteBot)
            try p.encode(bot, forKey: .bot)
            if purgeData {
                try p.encode(true, forKey: .purgeData)
            }
        case .resetBotContext(let bot):
            var p = try begin(.resetBotContext)
            try p.encode(bot, forKey: .bot)
        case .switchBotAgent(let bot, let agent):
            var p = try begin(.switchBotAgent)
            try p.encode(bot, forKey: .bot)
            try p.encode(agent, forKey: .agent)
        case .createLead(let agent):
            var p = try begin(.createLead)
            try p.encode(agent, forKey: .agent)
        case .makeLead(let bot):
            var p = try begin(.makeLead)
            try p.encode(bot, forKey: .bot)
        case .createBot(let agent):
            var p = try begin(.createBot)
            try p.encode(agent, forKey: .agent)
        case .updateAgent(let agent):
            var p = try begin(.updateAgent)
            try p.encode(agent, forKey: .agent)
        case .removeAgent(let agent):
            var p = try begin(.removeAgent)
            try p.encode(agent, forKey: .agent)
        case .stopSubagent(let name):
            var p = try begin(.stopSubagent)
            try p.encode(name, forKey: .name)
        case .tailnetStatus:
            _ = try begin(.tailnetStatus)
        case .tailnetPeers:
            _ = try begin(.tailnetPeers)
        case .tailnetLogout:
            _ = try begin(.tailnetLogout)
        case .openInRex(let bot, let threadId, let subagentName):
            var p = try begin(.openInRex)
            try p.encode(bot, forKey: .bot)
            try p.encodeIfPresent(threadId, forKey: .threadId)
            try p.encodeIfPresent(subagentName, forKey: .subagentName)
        case .answerBlocked(let threadId, let text):
            var p = try begin(.answerBlocked)
            try p.encode(threadId, forKey: .threadId)
            try p.encode(text, forKey: .text)
        case .respondToPermission(let threadId, let allow):
            var p = try begin(.respondToPermission)
            try p.encode(threadId, forKey: .threadId)
            try p.encode(allow, forKey: .allow)
        case .submitSurfaceAction(let surface, let actionName, let context, let data):
            var p = try begin(.submitSurfaceAction)
            try p.encode(surface, forKey: .surface)
            try p.encode(actionName, forKey: .actionName)
            try p.encodeIfPresent(context, forKey: .context)
            try p.encodeIfPresent(data, forKey: .data)
        case .dismissSurface(let surface):
            var p = try begin(.dismissSurface)
            try p.encode(surface, forKey: .surface)
        case .dispatchUserMessage(let threadId, let prompt, let displayPrompt, let segments, let attachments, let sendNow):
            var p = try begin(.dispatchUserMessage)
            try p.encode(threadId, forKey: .threadId)
            try p.encode(prompt, forKey: .prompt)
            try p.encode(displayPrompt, forKey: .displayPrompt)
            try p.encodeIfPresent(segments, forKey: .segments)
            try p.encode(attachments, forKey: .attachments)
            try p.encodeIfPresent(sendNow, forKey: .sendNow)
        case .retryTask(let task):
            var p = try begin(.retryTask)
            try p.encode(task, forKey: .task)
        case .cancelTask(let task):
            var p = try begin(.cancelTask)
            try p.encode(task, forKey: .task)
        case .stopConversation(let threadId):
            var p = try begin(.stopConversation)
            try p.encode(threadId, forKey: .threadId)
        case .createThread(let botId, let title, let targetDir, let projectId):
            var p = try begin(.createThread)
            try p.encode(botId, forKey: .botId)
            try p.encodeIfPresent(title, forKey: .title)
            try p.encodeIfPresent(targetDir, forKey: .targetDir)
            try p.encodeIfPresent(projectId, forKey: .projectId)
        case .closeThread(let threadId):
            var p = try begin(.closeThread)
            try p.encode(threadId, forKey: .threadId)
        case .renameThread(let threadId, let title):
            var p = try begin(.renameThread)
            try p.encode(threadId, forKey: .threadId)
            try p.encode(title, forKey: .title)
        case .reopenThread(let threadId):
            var p = try begin(.reopenThread)
            try p.encode(threadId, forKey: .threadId)
        case .listClosedThreads(let projectId, let cursor, let limit):
            var p = try begin(.listClosedThreads)
            try p.encode(projectId, forKey: .projectId)
            try p.encodeIfPresent(cursor, forKey: .cursor)
            try p.encodeIfPresent(limit, forKey: .limit)
        case .createProject(let name, let dir, let leadBotId, let newLead):
            var p = try begin(.createProject)
            try p.encode(name, forKey: .name)
            try p.encodeIfPresent(dir, forKey: .dir)
            try p.encodeIfPresent(leadBotId, forKey: .leadBotId)
            try p.encodeIfPresent(newLead, forKey: .newLead)
        case .updateProject(let projectId, let name, let dir, let leadBotId):
            var p = try begin(.updateProject)
            try p.encode(projectId, forKey: .projectId)
            try p.encodeIfPresent(name, forKey: .name)
            try p.encodeIfPresent(dir, forKey: .dir)
            try p.encodeIfPresent(leadBotId, forKey: .leadBotId)
        case .inviteProjectMember(let projectId, let botId):
            var p = try begin(.inviteProjectMember)
            try p.encode(projectId, forKey: .projectId)
            try p.encode(botId, forKey: .botId)
        case .removeProjectMember(let projectId, let botId):
            var p = try begin(.removeProjectMember)
            try p.encode(projectId, forKey: .projectId)
            try p.encode(botId, forKey: .botId)
        case .archiveProject(let projectId, let confirm):
            var p = try begin(.archiveProject)
            try p.encode(projectId, forKey: .projectId)
            try p.encodeIfPresent(confirm, forKey: .confirm)
        case .deleteProject(let projectId):
            var p = try begin(.deleteProject)
            try p.encode(projectId, forKey: .projectId)
        case .setConversationPinned(let threadId, let pinned):
            var p = try begin(.setConversationPinned)
            try p.encode(threadId, forKey: .threadId)
            try p.encode(pinned, forKey: .pinned)
        case .markRead(let threadId, let at):
            var p = try begin(.markRead)
            try p.encode(threadId, forKey: .threadId)
            try p.encode(at, forKey: .at)
        case .markUnread(let threadId):
            var p = try begin(.markUnread)
            try p.encode(threadId, forKey: .threadId)
        case .runScheduleNow(let schedule):
            var p = try begin(.runScheduleNow)
            try p.encode(schedule, forKey: .schedule)
        case .toggleScheduleEnabled(let schedule):
            var p = try begin(.toggleScheduleEnabled)
            try p.encode(schedule, forKey: .schedule)
        case .deleteSchedule(let schedule):
            var p = try begin(.deleteSchedule)
            try p.encode(schedule, forKey: .schedule)
        case .updateIMChannel(let config, let bot):
            var p = try begin(.updateIMChannel)
            try p.encode(config, forKey: .config)
            try p.encode(bot, forKey: .bot)
        case .removeIMChannel(let id, let bot):
            var p = try begin(.removeIMChannel)
            try p.encode(id, forKey: .id)
            try p.encode(bot, forKey: .bot)
        case .testIMConnection(let config):
            var p = try begin(.testIMConnection)
            try p.encode(config, forKey: .config)
        case .mcpSession(let botId, let cwds, let sessionKey):
            var p = try begin(.mcpSession)
            try p.encodeIfPresent(botId, forKey: .botId)
            try p.encode(cwds, forKey: .cwds)
            try p.encodeIfPresent(sessionKey, forKey: .sessionKey)
        case .mcpCall(let botId, let sessionKey, let tool, let arguments):
            var p = try begin(.mcpCall)
            try p.encode(botId, forKey: .botId)
            try p.encodeIfPresent(sessionKey, forKey: .sessionKey)
            try p.encode(tool, forKey: .tool)
            try p.encode(arguments, forKey: .arguments)
        case .hook(let botId, let sessionKey, let payload):
            var p = try begin(.hook)
            try p.encode(botId, forKey: .botId)
            try p.encodeIfPresent(sessionKey, forKey: .sessionKey)
            try p.encode(payload, forKey: .payload)
        case .statusLine(let botId, let sessionKey, let payload):
            var p = try begin(.statusLine)
            try p.encode(botId, forKey: .botId)
            try p.encodeIfPresent(sessionKey, forKey: .sessionKey)
            try p.encode(payload, forKey: .payload)
        case .refreshBotUsage(let botId):
            var p = try begin(.refreshBotUsage)
            try p.encode(botId, forKey: .botId)
        case .macResult(let response):
            var p = try begin(.macResult)
            try p.encode(response.id, forKey: .id)
            try p.encode(response.ok, forKey: .ok)
            try p.encode(response.output, forKey: .output)
        case .readFile(let path, let offset, let length):
            var p = try begin(.readFile)
            try p.encode(path, forKey: .path)
            try p.encode(offset, forKey: .offset)
            try p.encode(length, forKey: .length)
        case .uploadFile(let uploadId, let name, let offset, let data, let isLast):
            var p = try begin(.uploadFile)
            try p.encode(uploadId, forKey: .uploadId)
            try p.encode(name, forKey: .name)
            try p.encode(offset, forKey: .offset)
            try p.encode(data, forKey: .data)
            try p.encode(isLast, forKey: .isLast)
        case .taskHistory(let threadId, let beforeTaskId, let limit):
            var p = try begin(.taskHistory)
            try p.encode(threadId, forKey: .threadId)
            try p.encodeIfPresent(beforeTaskId, forKey: .beforeTaskId)
            try p.encode(limit, forKey: .limit)
        case .searchMessages(let query, let threadId, let limit, let projectsOnly):
            var p = try begin(.searchMessages)
            try p.encode(query, forKey: .query)
            try p.encodeIfPresent(threadId, forKey: .threadId)
            try p.encodeIfPresent(limit, forKey: .limit)
            if projectsOnly { try p.encode(true, forKey: .projectsOnly) }
        case .transcribeAudio(let audio):
            var p = try begin(.transcribeAudio)
            try p.encode(audio, forKey: .audio)
        case .secretStatus(let name):
            var p = try begin(.secretStatus)
            try p.encode(name, forKey: .name)
        case .setSecret(let name, let value):
            var p = try begin(.setSecret)
            try p.encode(name, forKey: .name)
            try p.encodeIfPresent(value, forKey: .value)
        case .updateClientPresence(let platform, let isActive, let focusedConversationId):
            var p = try begin(.updateClientPresence)
            try p.encode(platform, forKey: .platform)
            try p.encode(isActive, forKey: .isActive)
            try p.encodeIfPresent(focusedConversationId, forKey: .focusedConversationId)
        case .testBarkPush(let url, let encryptionKey):
            var p = try begin(.testBarkPush)
            try p.encodeIfPresent(url, forKey: .url)
            try p.encodeIfPresent(encryptionKey, forKey: .encryptionKey)
        case .deleteArtifact(let id):
            var p = try begin(.deleteArtifact)
            try p.encode(id, forKey: .id)
        case .saveArtifactCover(let id, let version, let data):
            var p = try begin(.saveArtifactCover)
            try p.encode(id, forKey: .id)
            try p.encode(version, forKey: .version)
            try p.encode(data, forKey: .data)
        }
    }

    /// 解码 `method` 与 `params`（无参方法兼容省略或 `null`）
    static func decodePayload<K: CodingKey>(
        from container: KeyedDecodingContainer<K>,
        methodKey: K,
        paramsKey: K
    ) throws -> EngineRequest {
        let rawMethod = try container.decode(String.self, forKey: methodKey)
        guard let method = MethodName(rawValue: rawMethod) else {
            throw DecodingError.dataCorruptedError(forKey: methodKey, in: container, debugDescription: "未知请求方法：\(rawMethod)")
        }

        // 无参方法直接返回，兼容 params 缺省或为 null
        switch method {
        case .snapshot: return .snapshot
        case .refreshBotStates: return .refreshBotStates
        case .reload: return .reload
        case .stopServer: return .stopServer
        case .shutdown: return .shutdown
        case .tailnetStatus: return .tailnetStatus
        case .tailnetPeers: return .tailnetPeers
        case .tailnetLogout: return .tailnetLogout
        default: break
        }

        let p = try container.nestedContainer(keyedBy: ParamKey.self, forKey: paramsKey)
        switch method {
        case .hello:
            return .hello(
                protocolVersion: try p.decode(Int.self, forKey: .protocolVersion),
                build: try p.decode(String.self, forKey: .build),
                client: try p.decode(ClientKind.self, forKey: .client),
                token: try p.decodeIfPresent(String.self, forKey: .token)
            )
        case .resume:
            return .resume(EventCursor(
                epoch: try p.decode(String.self, forKey: .epoch),
                seq: try p.decode(Int.self, forKey: .seq)
            ))
        case .updateServerSettings:
            return .updateServerSettings(try p.decode(ServerSettings.self, forKey: .settings))
        case .updateBot:
            return .updateBot(try p.decode(Bot.self, forKey: .bot))
        case .deleteBot:
            return .deleteBot(
                try p.decode(Bot.self, forKey: .bot),
                purgeData: try p.decodeIfPresent(Bool.self, forKey: .purgeData) ?? false
            )
        case .resetBotContext:
            return .resetBotContext(try p.decode(Bot.self, forKey: .bot))
        case .switchBotAgent:
            return .switchBotAgent(try p.decode(Bot.self, forKey: .bot), agent: try p.decode(ExternalAgent.self, forKey: .agent))
        case .createLead:
            return .createLead(agent: try p.decode(ExternalAgent.self, forKey: .agent))
        case .makeLead:
            return .makeLead(try p.decode(Bot.self, forKey: .bot))
        case .createBot:
            return .createBot(agent: try p.decode(ExternalAgent.self, forKey: .agent))
        case .updateAgent:
            return .updateAgent(try p.decode(ExternalAgent.self, forKey: .agent))
        case .removeAgent:
            return .removeAgent(try p.decode(ExternalAgent.self, forKey: .agent))
        case .stopSubagent:
            return .stopSubagent(name: try p.decode(String.self, forKey: .name))
        case .openInRex:
            return .openInRex(
                try p.decode(Bot.self, forKey: .bot),
                threadId: try p.decodeIfPresent(String.self, forKey: .threadId),
                subagentName: try p.decodeIfPresent(String.self, forKey: .subagentName)
            )
        case .answerBlocked:
            return .answerBlocked(threadId: try p.decode(String.self, forKey: .threadId), text: try p.decode(String.self, forKey: .text))
        case .respondToPermission:
            return .respondToPermission(threadId: try p.decode(String.self, forKey: .threadId), allow: try p.decode(Bool.self, forKey: .allow))
        case .submitSurfaceAction:
            return .submitSurfaceAction(
                try p.decode(BotSurface.self, forKey: .surface),
                actionName: try p.decode(String.self, forKey: .actionName),
                context: try p.decodeIfPresent([String: A2UIValue].self, forKey: .context),
                data: try p.decodeIfPresent([String: A2UIValue].self, forKey: .data)
            )
        case .dismissSurface:
            return .dismissSurface(try p.decode(BotSurface.self, forKey: .surface))
        case .dispatchUserMessage:
            return .dispatchUserMessage(
                threadId: try p.decode(String.self, forKey: .threadId),
                prompt: try p.decode(String.self, forKey: .prompt),
                displayPrompt: try p.decode(String.self, forKey: .displayPrompt),
                segments: try p.decodeIfPresent([MessageSegment].self, forKey: .segments),
                attachments: try p.decodeIfPresent(MessageAttachments.self, forKey: .attachments) ?? MessageAttachments(),
                sendNow: try p.decodeIfPresent(Bool.self, forKey: .sendNow)
            )
        case .retryTask:
            return .retryTask(try p.decode(DispatchTask.self, forKey: .task))
        case .cancelTask:
            return .cancelTask(try p.decode(DispatchTask.self, forKey: .task))
        case .stopConversation:
            return .stopConversation(threadId: try p.decode(String.self, forKey: .threadId))
        case .createThread:
            return .createThread(
                botId: try p.decode(String.self, forKey: .botId),
                title: try p.decodeIfPresent(String.self, forKey: .title),
                targetDir: try p.decodeIfPresent(String.self, forKey: .targetDir),
                projectId: try p.decodeIfPresent(String.self, forKey: .projectId)
            )
        case .closeThread:
            return .closeThread(threadId: try p.decode(String.self, forKey: .threadId))
        case .renameThread:
            return .renameThread(
                threadId: try p.decode(String.self, forKey: .threadId),
                title: try p.decode(String.self, forKey: .title)
            )
        case .reopenThread:
            return .reopenThread(threadId: try p.decode(String.self, forKey: .threadId))
        case .listClosedThreads:
            return .listClosedThreads(
                projectId: try p.decode(String.self, forKey: .projectId),
                cursor: try p.decodeIfPresent(String.self, forKey: .cursor),
                limit: try p.decodeIfPresent(Int.self, forKey: .limit)
            )
        case .createProject:
            return .createProject(
                name: try p.decode(String.self, forKey: .name),
                dir: try p.decodeIfPresent(String.self, forKey: .dir),
                leadBotId: try p.decodeIfPresent(String.self, forKey: .leadBotId),
                newLead: try p.decodeIfPresent(NewProjectLead.self, forKey: .newLead)
            )
        case .updateProject:
            return .updateProject(
                projectId: try p.decode(String.self, forKey: .projectId),
                name: try p.decodeIfPresent(String.self, forKey: .name),
                dir: try p.decodeIfPresent(String.self, forKey: .dir),
                leadBotId: try p.decodeIfPresent(String.self, forKey: .leadBotId)
            )
        case .inviteProjectMember:
            return .inviteProjectMember(
                projectId: try p.decode(String.self, forKey: .projectId),
                botId: try p.decode(String.self, forKey: .botId)
            )
        case .removeProjectMember:
            return .removeProjectMember(
                projectId: try p.decode(String.self, forKey: .projectId),
                botId: try p.decode(String.self, forKey: .botId)
            )
        case .archiveProject:
            return .archiveProject(
                projectId: try p.decode(String.self, forKey: .projectId),
                confirm: try p.decodeIfPresent(Bool.self, forKey: .confirm)
            )
        case .deleteProject:
            return .deleteProject(projectId: try p.decode(String.self, forKey: .projectId))
        case .setConversationPinned:
            return .setConversationPinned(
                threadId: try p.decode(String.self, forKey: .threadId),
                pinned: try p.decode(Bool.self, forKey: .pinned)
            )
        case .markRead:
            return .markRead(
                threadId: try p.decode(String.self, forKey: .threadId),
                at: try p.decode(Date.self, forKey: .at)
            )
        case .markUnread:
            return .markUnread(threadId: try p.decode(String.self, forKey: .threadId))
        case .runScheduleNow:
            return .runScheduleNow(try p.decode(BotSchedule.self, forKey: .schedule))
        case .toggleScheduleEnabled:
            return .toggleScheduleEnabled(try p.decode(BotSchedule.self, forKey: .schedule))
        case .deleteSchedule:
            return .deleteSchedule(try p.decode(BotSchedule.self, forKey: .schedule))
        case .updateIMChannel:
            return .updateIMChannel(try p.decode(IMChannelConfig.self, forKey: .config), bot: try p.decode(Bot.self, forKey: .bot))
        case .removeIMChannel:
            return .removeIMChannel(id: try p.decode(String.self, forKey: .id), bot: try p.decode(Bot.self, forKey: .bot))
        case .testIMConnection:
            return .testIMConnection(try p.decode(IMChannelConfig.self, forKey: .config))
        case .mcpSession:
            return .mcpSession(
                botId: try p.decodeIfPresent(String.self, forKey: .botId),
                cwds: try p.decode([String].self, forKey: .cwds),
                sessionKey: try p.decodeIfPresent(String.self, forKey: .sessionKey)
            )
        case .mcpCall:
            return .mcpCall(
                botId: try p.decode(String.self, forKey: .botId),
                sessionKey: try p.decodeIfPresent(String.self, forKey: .sessionKey),
                tool: try p.decode(String.self, forKey: .tool),
                arguments: try p.decode(String.self, forKey: .arguments)
            )
        case .hook:
            return .hook(
                botId: try p.decode(String.self, forKey: .botId),
                sessionKey: try p.decodeIfPresent(String.self, forKey: .sessionKey),
                payload: try p.decode(Data.self, forKey: .payload)
            )
        case .statusLine:
            return .statusLine(
                botId: try p.decode(String.self, forKey: .botId),
                sessionKey: try p.decodeIfPresent(String.self, forKey: .sessionKey),
                payload: try p.decode(Data.self, forKey: .payload)
            )
        case .refreshBotUsage:
            return .refreshBotUsage(botId: try p.decode(String.self, forKey: .botId))
        case .macResult:
            return .macResult(SystemActionResponse(
                id: try p.decode(String.self, forKey: .id),
                ok: try p.decode(Bool.self, forKey: .ok),
                output: try p.decode(String.self, forKey: .output)
            ))
        case .readFile:
            return .readFile(
                path: try p.decode(String.self, forKey: .path),
                offset: try p.decode(Int.self, forKey: .offset),
                length: try p.decode(Int.self, forKey: .length)
            )
        case .uploadFile:
            return .uploadFile(
                uploadId: try p.decode(String.self, forKey: .uploadId),
                name: try p.decode(String.self, forKey: .name),
                offset: try p.decode(Int.self, forKey: .offset),
                data: try p.decode(Data.self, forKey: .data),
                isLast: try p.decode(Bool.self, forKey: .isLast)
            )
        case .taskHistory:
            return .taskHistory(
                threadId: try p.decode(String.self, forKey: .threadId),
                beforeTaskId: try p.decodeIfPresent(String.self, forKey: .beforeTaskId),
                limit: try p.decode(Int.self, forKey: .limit)
            )
        case .searchMessages:
            return .searchMessages(
                query: try p.decode(String.self, forKey: .query),
                threadId: try p.decodeIfPresent(String.self, forKey: .threadId),
                limit: try p.decodeIfPresent(Int.self, forKey: .limit),
                projectsOnly: try p.decodeIfPresent(Bool.self, forKey: .projectsOnly) ?? false
            )
        case .transcribeAudio:
            return .transcribeAudio(try p.decode(Data.self, forKey: .audio))
        case .secretStatus:
            return .secretStatus(name: try p.decode(String.self, forKey: .name))
        case .setSecret:
            return .setSecret(
                name: try p.decode(String.self, forKey: .name),
                value: try p.decodeIfPresent(String.self, forKey: .value)
            )
        case .updateClientPresence:
            return .updateClientPresence(
                platform: try p.decode(String.self, forKey: .platform),
                isActive: try p.decode(Bool.self, forKey: .isActive),
                focusedConversationId: try p.decodeIfPresent(String.self, forKey: .focusedConversationId)
            )
        case .testBarkPush:
            return .testBarkPush(
                url: try p.decodeIfPresent(String.self, forKey: .url),
                encryptionKey: try p.decodeIfPresent(String.self, forKey: .encryptionKey)
            )
        case .deleteArtifact:
            return .deleteArtifact(id: try p.decode(String.self, forKey: .id))
        case .saveArtifactCover:
            return .saveArtifactCover(
                id: try p.decode(String.self, forKey: .id),
                version: try p.decode(Int.self, forKey: .version),
                data: try p.decode(Data.self, forKey: .data)
            )
        case .snapshot, .refreshBotStates, .reload, .stopServer, .shutdown, .tailnetStatus, .tailnetPeers, .tailnetLogout:
            fatalError("无参方法已在上方返回")
        }
    }
}

// MARK: - EngineReply、ServerFrame 与 InboundServerFrame 编解码

extension EngineReply: Codable {
    private enum EnvelopeKey: String, CodingKey {
        case result
        case error
    }

    private enum ResultKey: String, CodingKey {
        case protocolVersion
        case build
        case snapshot
        case cursor
        case data
        case totalSize
        case bot
        case thread
        case project
        case closedThreads
        case nextCursor
        case blockers
        case needsConfirm
        case archived
        case imTest
        case mcpSession
        case text
        case tailnetStatus
        case peers
        case tasks
        case surfaces
        case hasMore
        case conversations
        case totalHits
        case secretStatus
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: EnvelopeKey.self)
        self = try Self.decodePayload(from: c, resultKey: .result, errorKey: .error)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: EnvelopeKey.self)
        try encodePayload(into: &c, resultKey: .result, errorKey: .error)
    }

    /// 编码应答载荷（成功写入 `result`，失败写入 `error`）
    func encodePayload<K: CodingKey>(
        into container: inout KeyedEncodingContainer<K>,
        resultKey: K,
        errorKey: K
    ) throws {
        if case .failure(let message) = self {
            try container.encode(RPCError(code: RPCError.failedCode, message: message), forKey: errorKey)
            return
        }
        var r = container.nestedContainer(keyedBy: ResultKey.self, forKey: resultKey)
        switch self {
        case .ok:
            break
        case .hello(let protocolVersion, let build):
            try r.encode(protocolVersion, forKey: .protocolVersion)
            try r.encode(build, forKey: .build)
        case .snapshot(let snapshot, let cursor):
            try r.encode(snapshot, forKey: .snapshot)
            try r.encode(cursor, forKey: .cursor)
        case .fileChunk(let data, let totalSize):
            try r.encode(data, forKey: .data)
            try r.encode(totalSize, forKey: .totalSize)
        case .bot(let bot):
            try r.encode(bot, forKey: .bot)
        case .thread(let thread):
            try r.encode(thread, forKey: .thread)
        case .project(let result):
            try r.encode(result.project, forKey: .project)
            try r.encode(result.blockers, forKey: .blockers)
            try r.encode(result.needsConfirm, forKey: .needsConfirm)
            try r.encode(result.archived, forKey: .archived)
        case .closedThreads(let threads, let nextCursor):
            try r.encode(threads, forKey: .closedThreads)
            try r.encodeIfPresent(nextCursor, forKey: .nextCursor)
        case .imTest(let result):
            try r.encode(result, forKey: .imTest)
        case .mcpSession(let session):
            // 显式输出 `"mcpSession": null`，以区分空对象 `{}` 的 `.ok` 应答
            if let session {
                try r.encode(session, forKey: .mcpSession)
            } else {
                try r.encodeNil(forKey: .mcpSession)
            }
        case .text(let value):
            try r.encode(value, forKey: .text)
        case .tailnetStatus(let status):
            try r.encode(status, forKey: .tailnetStatus)
        case .tailnetPeers(let peers):
            try r.encode(peers, forKey: .peers)
        case .taskHistory(let page):
            try r.encode(page.tasks, forKey: .tasks)
            try r.encode(page.surfaces, forKey: .surfaces)
            try r.encode(page.hasMore, forKey: .hasMore)
        case .searchMessages(let page):
            try r.encode(page.conversations, forKey: .conversations)
            try r.encode(page.totalHits, forKey: .totalHits)
            try r.encode(page.hasMore, forKey: .hasMore)
        case .secretStatus(let status):
            try r.encode(status, forKey: .secretStatus)
        case .failure:
            break
        }
    }

    /// 按不重叠特征键无状态解码应答载荷
    static func decodePayload<K: CodingKey>(
        from container: KeyedDecodingContainer<K>,
        resultKey: K,
        errorKey: K
    ) throws -> EngineReply {
        if container.contains(errorKey), !(try container.decodeNil(forKey: errorKey)) {
            let error = try container.decode(RPCError.self, forKey: errorKey)
            return .failure(error.message)
        }
        guard container.contains(resultKey), !(try container.decodeNil(forKey: resultKey)) else {
            return .ok
        }
        let r = try container.nestedContainer(keyedBy: ResultKey.self, forKey: resultKey)
        if r.contains(.protocolVersion) {
            return .hello(
                protocolVersion: try r.decode(Int.self, forKey: .protocolVersion),
                build: try r.decode(String.self, forKey: .build)
            )
        }
        if r.contains(.snapshot) {
            return .snapshot(
                try r.decode(EngineSnapshot.self, forKey: .snapshot),
                cursor: try r.decode(EventCursor.self, forKey: .cursor)
            )
        }
        if r.contains(.totalSize) {
            return .fileChunk(
                try r.decode(Data.self, forKey: .data),
                totalSize: try r.decode(Int.self, forKey: .totalSize)
            )
        }
        if r.contains(.bot) {
            return .bot(try r.decode(Bot.self, forKey: .bot))
        }
        if r.contains(.thread) {
            return .thread(try r.decode(BotThread.self, forKey: .thread))
        }
        if r.contains(.project) {
            return .project(ProjectResult(
                project: try r.decode(Project.self, forKey: .project),
                blockers: try r.decodeIfPresent([String].self, forKey: .blockers) ?? [],
                needsConfirm: try r.decodeIfPresent(Bool.self, forKey: .needsConfirm) ?? false,
                archived: try r.decodeIfPresent(Bool.self, forKey: .archived) ?? false
            ))
        }
        if r.contains(.closedThreads) {
            return .closedThreads(
                try r.decodeIfPresent([BotThread].self, forKey: .closedThreads) ?? [],
                nextCursor: try r.decodeIfPresent(String.self, forKey: .nextCursor)
            )
        }
        if r.contains(.imTest) {
            return .imTest(try r.decode(IMTestResult.self, forKey: .imTest))
        }
        if r.contains(.mcpSession) {
            return .mcpSession(try r.decodeIfPresent(MCPSession.self, forKey: .mcpSession))
        }
        if r.contains(.text) {
            return .text(try r.decode(String.self, forKey: .text))
        }
        if r.contains(.tailnetStatus) {
            return .tailnetStatus(try r.decode(TailnetStatus.self, forKey: .tailnetStatus))
        }
        if r.contains(.peers) {
            return .tailnetPeers(try r.decode([TailnetPeer].self, forKey: .peers))
        }
        if r.contains(.conversations) {
            return .searchMessages(SearchMessagesPage(
                conversations: try r.decodeIfPresent([SearchConversationGroup].self, forKey: .conversations) ?? [],
                totalHits: try r.decodeIfPresent(Int.self, forKey: .totalHits) ?? 0,
                hasMore: try r.decodeIfPresent(Bool.self, forKey: .hasMore) ?? false
            ))
        }
        if r.contains(.tasks) {
            return .taskHistory(TaskHistoryPage(
                tasks: try r.decodeIfPresent([DispatchTask].self, forKey: .tasks) ?? [],
                surfaces: try r.decodeIfPresent([BotSurface].self, forKey: .surfaces) ?? [],
                hasMore: try r.decode(Bool.self, forKey: .hasMore)
            ))
        }
        if r.contains(.secretStatus) {
            return .secretStatus(try r.decode(SecretStatus.self, forKey: .secretStatus))
        }
        return .ok
    }
}

extension InboundServerFrame: Decodable {
    private enum CodingKeys: String, CodingKey {
        case id
        case result
        case error
        case event
        case seq
        case data
        case invoke
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if c.contains(.invoke), !(try c.decodeNil(forKey: .invoke)) {
            let request = try c.decode(SystemActionRequest.self, forKey: .invoke)
            self = .frame(.invoke(request))
            return
        }
        if c.contains(.event), !(try c.decodeNil(forKey: .event)) {
            let name = try c.decode(String.self, forKey: .event)
            let seq = try c.decodeIfPresent(Int.self, forKey: .seq)
            if let event = try EngineEvent.decodePayload(name: name, from: c, dataKey: .data) {
                let resolvedSeq = try c.decode(Int.self, forKey: .seq)
                self = .frame(.event(event, seq: resolvedSeq))
            } else {
                self = .unknownEvent(name: name, seq: seq)
            }
            return
        }
        if c.contains(.id), !(try c.decodeNil(forKey: .id)) {
            let id = try c.decode(Int.self, forKey: .id)
            let reply = try EngineReply.decodePayload(from: c, resultKey: .result, errorKey: .error)
            self = .frame(.reply(id: id, reply))
            return
        }
        throw DecodingError.dataCorrupted(
            DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "无法识别的 ServerFrame 帧结构")
        )
    }
}

extension ServerFrame: Codable {
    private enum CodingKeys: String, CodingKey {
        case id
        case result
        case error
        case event
        case seq
        case data
        case invoke
    }

    public init(from decoder: Decoder) throws {
        let inbound = try InboundServerFrame(from: decoder)
        switch inbound {
        case .frame(let frame):
            self = frame
        case .unknownEvent(let name, _):
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "未知事件名：\(name)")
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .reply(let id, let reply):
            try c.encode(id, forKey: .id)
            try reply.encodePayload(into: &c, resultKey: .result, errorKey: .error)
        case .event(let event, let seq):
            try c.encode(seq, forKey: .seq)
            try event.encodePayload(into: &c, eventKey: .event, dataKey: .data)
        case .invoke(let request):
            try c.encode(request, forKey: .invoke)
        }
    }
}
