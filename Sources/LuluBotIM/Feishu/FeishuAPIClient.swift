import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import LuluBotCore

/// 飞书机器人自身元信息（GET /open-apis/bot/v3/info）
public struct FeishuBotInfo: Equatable, Sendable {
    public let appName: String
    public let openId: String

    public init(appName: String, openId: String) {
        self.appName = appName
        self.openId = openId
    }
}

/// 飞书 WebSocket 建连端点响应
public struct FeishuWSEndpoint: Equatable, Sendable {
    public let url: URL
    public let pingIntervalSeconds: TimeInterval

    public init(url: URL, pingIntervalSeconds: TimeInterval) {
        self.url = url
        self.pingIntervalSeconds = pingIntervalSeconds
    }
}

/// 飞书回复 Markdown 格式化与分片工具（独立纯函数，便于单测）
public enum FeishuMarkdownFormatter {
    /// 飞书交互卡片单条消息安全字符上限（官方卡片约 30KB，预留 JSON 包装余量）
    public static let maxChunkCharacters = 8_000
    /// 独占一行的飞书图片 Markdown 正则（匹配 ![alt](img_xxx)）
    private static let standaloneFeishuImagePattern = #"^\s*!\[([^\]]*)\]\((img_[^\s)]+)\)\s*$"#
    /// 飞书 2.0 卡片图片缩放模式（水平铺满容器宽度）
    private static let cardImageScaleType = "fit_horizontal"
    /// 围栏代码块最小定界符长度
    private static let minCodeFenceLength = 3

    /// 将长 Markdown 按段落边界安全分片
    public static func splitChunks(_ markdown: String, maxLength: Int = maxChunkCharacters) -> [String] {
        let trimmed = markdown.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let limit = max(1, maxLength)
        guard trimmed.count > limit else { return [trimmed] }

        var chunks: [String] = []
        var current = ""
        for paragraph in trimmed.components(separatedBy: "\n\n") {
            let candidate = current.isEmpty ? paragraph : "\(current)\n\n\(paragraph)"
            if candidate.count <= limit {
                current = candidate
                continue
            }
            if !current.isEmpty {
                chunks.append(current)
                current = ""
            }
            if paragraph.count <= limit {
                current = paragraph
            } else {
                var remaining = paragraph[...]
                while !remaining.isEmpty {
                    let end = remaining.index(remaining.startIndex, offsetBy: min(limit, remaining.count))
                    chunks.append(String(remaining[..<end]))
                    remaining = remaining[end...]
                }
            }
        }
        if !current.isEmpty {
            chunks.append(current)
        }
        return chunks
    }

    /// 构造飞书 Schema 2.0 Markdown 交互卡片 JSON 字符串
    public static func interactiveCardJSON(markdown: String) throws -> String {
        let elements = buildCardElements(from: markdown)
        let payload: [String: Any] = [
            "schema": "2.0",
            "config": [
                "wide_screen_mode": true
            ],
            "body": [
                "elements": elements
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        return String(decoding: data, as: UTF8.self)
    }

    /// 扫描 Markdown 并按独占行飞书图片拆分为交互卡片元素列表
    private static func buildCardElements(from markdown: String) -> [[String: Any]] {
        guard let regex = try? NSRegularExpression(pattern: standaloneFeishuImagePattern) else {
            return [["tag": "markdown", "content": markdown]]
        }

        let lines = markdown.components(separatedBy: "\n")
        var elements: [[String: Any]] = []
        var textLines: [String] = []
        var hasStandaloneImage = false
        var activeFenceChar: Character?
        var activeFenceLength = 0

        func flushTextLines() {
            let segment = textLines
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            textLines.removeAll(keepingCapacity: true)
            if !segment.isEmpty {
                elements.append([
                    "tag": "markdown",
                    "content": segment
                ])
            }
        }

        for line in lines {
            if let fenceChar = activeFenceChar {
                textLines.append(line)
                if isClosingFence(line, fenceChar: fenceChar, minLength: activeFenceLength) {
                    activeFenceChar = nil
                    activeFenceLength = 0
                }
                continue
            }

            if let opening = openingFence(line) {
                activeFenceChar = opening.char
                activeFenceLength = opening.length
                textLines.append(line)
                continue
            }

            if let image = matchStandaloneFeishuImage(line, regex: regex) {
                hasStandaloneImage = true
                flushTextLines()
                elements.append([
                    "tag": "img",
                    "img_key": image.imgKey,
                    "alt": [
                        "tag": "plain_text",
                        "content": image.alt
                    ],
                    "preview": true,
                    "scale_type": cardImageScaleType
                ])
            } else {
                textLines.append(line)
            }
        }

        guard hasStandaloneImage else {
            return [["tag": "markdown", "content": markdown]]
        }

        flushTextLines()
        return elements
    }

    private static func matchStandaloneFeishuImage(
        _ line: String,
        regex: NSRegularExpression
    ) -> (alt: String, imgKey: String)? {
        let nsLine = line as NSString
        let range = NSRange(location: 0, length: nsLine.length)
        guard let match = regex.firstMatch(in: line, range: range),
              match.numberOfRanges >= 3 else {
            return nil
        }
        let alt = nsLine.substring(with: match.range(at: 1))
        let imgKey = nsLine.substring(with: match.range(at: 2))
        return (alt: alt, imgKey: imgKey)
    }

    private static func openingFence(_ line: String) -> (char: Character, length: Int)? {
        let trimmed = line.drop { $0 == " " || $0 == "\t" }
        guard let first = trimmed.first, first == "`" || first == "~" else { return nil }
        let runLength = trimmed.prefix { $0 == first }.count
        guard runLength >= minCodeFenceLength else { return nil }
        let rest = trimmed.dropFirst(runLength)
        if first == "`", rest.contains("`") {
            return nil
        }
        return (char: first, length: runLength)
    }

    private static func isClosingFence(_ line: String, fenceChar: Character, minLength: Int) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= minLength else { return false }
        return trimmed.allSatisfy { $0 == fenceChar }
    }

    /// 构造飞书纯文本消息 content JSON 字符串
    public static func plainTextJSON(_ text: String) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: ["text": text])
        return String(decoding: data, as: UTF8.self)
    }
}

/// 飞书 OpenAPI 客户端：管理 tenant_access_token 缓存、获取机器人信息与 WS 端点、发回复与下载图片
public actor FeishuAPIClient {
    /// Token 提前刷新窗口（秒）
    private static let tokenRefreshLeadSeconds: TimeInterval = 300
    /// 默认心跳间隔（秒，服务端未下发时兜底）
    private static let defaultPingIntervalSeconds: TimeInterval = 120
    /// 单次 HTTP 请求超时（秒）
    private static let requestTimeoutSeconds: TimeInterval = 30
    /// 图片上传请求超时（秒）
    private static let uploadTimeoutSeconds: TimeInterval = 60
    /// 飞书消息图片上传类型字段值
    private static let uploadImageTypeMessage = "message"

    private let config: FeishuChannelConfig
    private let session: URLSession
    private var cachedToken: String?
    private var tokenExpiresAt: Date = .distantPast

    public init(config: FeishuChannelConfig, session: URLSession = .shared) {
        self.config = config
        self.session = session
    }

    /// 获取或复用有效的 tenant_access_token
    public func tenantAccessToken(forceRefresh: Bool = false) async throws -> String {
        if !forceRefresh, let cachedToken, Date() < tokenExpiresAt {
            return cachedToken
        }
        let url = try endpointURL("/open-apis/auth/v3/tenant_access_token/internal")
        var request = URLRequest(url: url, timeoutInterval: Self.requestTimeoutSeconds)
        request.httpMethod = "POST"
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "app_id": config.appId.trimmingCharacters(in: .whitespacesAndNewlines),
            "app_secret": config.appSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        ])

        let (data, _) = try await perform(request)
        let json = try parseJSONObject(data)
        try ensureSuccess(json)
        guard let token = json["tenant_access_token"] as? String, !token.isEmpty else {
            throw IMChannelError.apiError(code: -1, message: "missing tenant_access_token")
        }
        let expireSeconds = TimeInterval((json["expire"] as? Int) ?? 7200)
        cachedToken = token
        tokenExpiresAt = Date().addingTimeInterval(max(60, expireSeconds - Self.tokenRefreshLeadSeconds))
        return token
    }

    /// 查询当前机器人信息（用于获取机器人 open_id 识别群聊 @ 与测试连接）
    public func fetchBotInfo() async throws -> FeishuBotInfo {
        let token = try await tenantAccessToken()
        let url = try endpointURL("/open-apis/bot/v3/info")
        var request = URLRequest(url: url, timeoutInterval: Self.requestTimeoutSeconds)
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        let (data, _) = try await perform(request)
        let json = try parseJSONObject(data)
        try ensureSuccess(json)
        let bot = json["bot"] as? [String: Any] ?? [:]
        return FeishuBotInfo(
            appName: bot["app_name"] as? String ?? "",
            openId: bot["open_id"] as? String ?? ""
        )
    }

    /// 获取飞书 WebSocket 长连接动态地址与心跳配置
    public func fetchWSEndpoint() async throws -> FeishuWSEndpoint {
        let url = try endpointURL("/callback/ws/endpoint")
        var request = URLRequest(url: url, timeoutInterval: Self.requestTimeoutSeconds)
        request.httpMethod = "POST"
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("zh", forHTTPHeaderField: "locale")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "AppID": config.appId.trimmingCharacters(in: .whitespacesAndNewlines),
            "AppSecret": config.appSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        ])

        let (data, _) = try await perform(request)
        let json = try parseJSONObject(data)
        try ensureSuccess(json)
        let payload = json["data"] as? [String: Any] ?? [:]
        guard let urlString = payload["URL"] as? String, let wsURL = URL(string: urlString) else {
            throw IMChannelError.apiError(code: -1, message: "missing WebSocket URL")
        }
        let clientConfig = payload["ClientConfig"] as? [String: Any]
        let pingInterval = TimeInterval((clientConfig?["PingInterval"] as? Int) ?? Int(Self.defaultPingIntervalSeconds))
        return FeishuWSEndpoint(url: wsURL, pingIntervalSeconds: max(15, pingInterval))
    }

    /// 向飞书发送 Markdown 回复（自动上传本地图片并替换为 image_key，优先交互卡片渲染 Markdown，长内容自动分片，卡片失败回退纯文本）
    public func sendMarkdownReply(_ markdown: String, to target: IMReplyTarget) async throws {
        let resolvedMarkdown = await FeishuLocalImageResolver.resolveMarkdownImages(in: markdown) { fileURL in
            try await self.uploadImage(fileURL: fileURL)
        }
        let chunks = FeishuMarkdownFormatter.splitChunks(resolvedMarkdown)
        guard !chunks.isEmpty else { return }

        for (index, chunk) in chunks.enumerated() {
            let useReplyAPI = (index == 0 && !target.replyToMessageId.isEmpty)
            let cardContent = try FeishuMarkdownFormatter.interactiveCardJSON(markdown: chunk)
            do {
                if useReplyAPI {
                    try await replyMessage(messageId: target.replyToMessageId, msgType: "interactive", content: cardContent)
                } else {
                    try await sendMessage(chatId: target.chatId, msgType: "interactive", content: cardContent)
                }
            } catch {
                // 卡片渲染受限或内容不兼容时降级为纯文本，确保回复必达
                let textContent = try FeishuMarkdownFormatter.plainTextJSON(chunk)
                if useReplyAPI {
                    try await replyMessage(messageId: target.replyToMessageId, msgType: "text", content: textContent)
                } else {
                    try await sendMessage(chatId: target.chatId, msgType: "text", content: textContent)
                }
            }
        }
    }

    /// 发送交互卡片（有原消息时引用回复，否则发往对应会话），返回新消息的 message_id
    public func sendInteractiveCard(cardJSON: String, to target: IMReplyTarget) async throws -> String {
        let messageId: String
        if !target.replyToMessageId.isEmpty {
            messageId = try await replyMessage(
                messageId: target.replyToMessageId,
                msgType: "interactive",
                content: cardJSON
            )
        } else {
            messageId = try await sendMessage(
                chatId: target.chatId,
                msgType: "interactive",
                content: cardJSON
            )
        }
        guard !messageId.isEmpty else {
            throw IMChannelError.apiError(code: -1, message: "missing message_id")
        }
        return messageId
    }

    /// 原地更新已发送的交互卡片内容（PATCH /open-apis/im/v1/messages/:message_id）
    public func updateInteractiveCard(messageId: String, cardJSON: String) async throws {
        let token = try await tenantAccessToken()
        let encodedId = messageId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? messageId
        let url = try endpointURL("/open-apis/im/v1/messages/\(encodedId)")
        var request = URLRequest(url: url, timeoutInterval: Self.requestTimeoutSeconds)
        request.httpMethod = "PATCH"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "content": cardJSON
        ])

        let (data, _) = try await perform(request)
        let json = try parseJSONObject(data)
        try ensureSuccess(json)
    }

    /// 上传本地图片到飞书消息媒体库（POST /open-apis/im/v1/images），返回 image_key
    public func uploadImage(fileURL: URL) async throws -> String {
        let standardizedURL = fileURL.standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: standardizedURL.path, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            throw IMChannelError.invalidConfiguration("image file not found: \(standardizedURL.path)")
        }
        guard let mimeType = FeishuLocalImageResolver.mimeType(for: standardizedURL) else {
            throw IMChannelError.invalidConfiguration("unsupported image format: \(standardizedURL.pathExtension)")
        }
        let fileData: Data
        do {
            fileData = try Data(contentsOf: standardizedURL)
        } catch {
            throw IMChannelError.invalidConfiguration("failed to read image: \(error.localizedDescription)")
        }
        guard !fileData.isEmpty else {
            throw IMChannelError.invalidConfiguration("image file is empty: \(standardizedURL.path)")
        }
        guard fileData.count <= FeishuLocalImageResolver.maxUploadImageBytes else {
            throw IMChannelError.invalidConfiguration("image exceeds 10MB limit: \(fileData.count) bytes")
        }

        let token = try await tenantAccessToken()
        let url = try endpointURL("/open-apis/im/v1/images")
        let boundary = "LuluBotBoundary-\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        let safeFileName = Self.sanitizedMultipartFileName(standardizedURL.lastPathComponent)

        var request = URLRequest(url: url, timeoutInterval: Self.uploadTimeoutSeconds)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.buildImageUploadMultipartBody(
            boundary: boundary,
            imageType: Self.uploadImageTypeMessage,
            fileName: safeFileName,
            mimeType: mimeType,
            fileData: fileData
        )

        let (data, _) = try await perform(request)
        let json = try parseJSONObject(data)
        try ensureSuccess(json)
        let payload = json["data"] as? [String: Any] ?? [:]
        guard let imageKey = payload["image_key"] as? String, !imageKey.isEmpty else {
            throw IMChannelError.apiError(code: -1, message: "missing image_key")
        }
        return imageKey
    }

    /// 下载消息中的图片资源到临时目录
    public func downloadImage(messageId: String, imageKey: String) async throws -> URL {
        let token = try await tenantAccessToken()
        let encodedMsgId = messageId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? messageId
        let encodedKey = imageKey.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? imageKey
        let url = try endpointURL("/open-apis/im/v1/messages/\(encodedMsgId)/resources/\(encodedKey)?type=image")
        var request = URLRequest(url: url, timeoutInterval: Self.requestTimeoutSeconds)
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        let (data, response) = try await perform(request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw IMChannelError.apiError(code: http.statusCode, message: "failed to download image")
        }
        let ext = Self.imageExtension(for: (response as? HTTPURLResponse)?.mimeType, data: data)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lulubot-im-feishu", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fileURL = dir.appendingPathComponent("\(UUID().uuidString.lowercased()).\(ext)")
        try data.write(to: fileURL, options: .atomic)
        return fileURL
    }

    /// 下载消息中的文件资源到临时目录（保留原文件名并隔离于独立子目录，避免同名覆盖）
    public func downloadFile(messageId: String, fileKey: String, fileName: String) async throws -> URL {
        let token = try await tenantAccessToken()
        let encodedMsgId = messageId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? messageId
        let encodedKey = fileKey.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? fileKey
        let url = try endpointURL("/open-apis/im/v1/messages/\(encodedMsgId)/resources/\(encodedKey)?type=file")
        var request = URLRequest(url: url, timeoutInterval: Self.requestTimeoutSeconds)
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        let (data, response) = try await perform(request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw IMChannelError.apiError(code: http.statusCode, message: "failed to download file")
        }
        let safeName = Self.sanitizedFileName(fileName, fallback: fileKey)
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lulubot-im-feishu", isDirectory: true)
            .appendingPathComponent(UUID().uuidString.lowercased(), isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fileURL = dir.appendingPathComponent(safeName)
        try data.write(to: fileURL, options: .atomic)
        return fileURL
    }

    /// 给指定消息添加表情回复，返回生成的 reaction_id（供回复完成后移除）
    public func addReaction(messageId: String, emojiType: String) async throws -> String {
        let token = try await tenantAccessToken()
        let encodedMsgId = messageId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? messageId
        let url = try endpointURL("/open-apis/im/v1/messages/\(encodedMsgId)/reactions")
        var request = URLRequest(url: url, timeoutInterval: Self.requestTimeoutSeconds)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "reaction_type": ["emoji_type": emojiType]
        ])

        let (data, _) = try await perform(request)
        let json = try parseJSONObject(data)
        try ensureSuccess(json)
        let payload = json["data"] as? [String: Any] ?? [:]
        guard let reactionId = payload["reaction_id"] as? String, !reactionId.isEmpty else {
            throw IMChannelError.apiError(code: -1, message: "missing reaction_id")
        }
        return reactionId
    }

    /// 移除指定消息上的表情回复
    public func deleteReaction(messageId: String, reactionId: String) async throws {
        let token = try await tenantAccessToken()
        let encodedMsgId = messageId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? messageId
        let encodedReactionId = reactionId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? reactionId
        let url = try endpointURL("/open-apis/im/v1/messages/\(encodedMsgId)/reactions/\(encodedReactionId)")
        var request = URLRequest(url: url, timeoutInterval: Self.requestTimeoutSeconds)
        request.httpMethod = "DELETE"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        let (data, _) = try await perform(request)
        let json = try parseJSONObject(data)
        try ensureSuccess(json)
    }

    @discardableResult
    private func replyMessage(messageId: String, msgType: String, content: String) async throws -> String {
        let token = try await tenantAccessToken()
        let encodedId = messageId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? messageId
        let url = try endpointURL("/open-apis/im/v1/messages/\(encodedId)/reply")
        var request = URLRequest(url: url, timeoutInterval: Self.requestTimeoutSeconds)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "msg_type": msgType,
            "content": content
        ])

        let (data, _) = try await perform(request)
        let json = try parseJSONObject(data)
        try ensureSuccess(json)
        let payload = json["data"] as? [String: Any]
        return payload?["message_id"] as? String ?? ""
    }

    @discardableResult
    private func sendMessage(chatId: String, msgType: String, content: String) async throws -> String {
        let token = try await tenantAccessToken()
        let url = try endpointURL("/open-apis/im/v1/messages?receive_id_type=chat_id")
        var request = URLRequest(url: url, timeoutInterval: Self.requestTimeoutSeconds)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "receive_id": chatId,
            "msg_type": msgType,
            "content": content
        ])

        let (data, _) = try await perform(request)
        let json = try parseJSONObject(data)
        try ensureSuccess(json)
        let payload = json["data"] as? [String: Any]
        return payload?["message_id"] as? String ?? ""
    }

    private func endpointURL(_ path: String) throws -> URL {
        guard let url = URL(string: config.domain.baseURL + path) else {
            throw IMChannelError.invalidConfiguration("invalid endpoint \(path)")
        }
        return url
    }

    private func perform(_ request: URLRequest) async throws -> (Data, URLResponse) {
        do {
            return try await session.data(for: request)
        } catch {
            throw IMChannelError.networkError(error.localizedDescription)
        }
    }

    private func parseJSONObject(_ data: Data) throws -> [String: Any] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw IMChannelError.networkError("invalid JSON response")
        }
        return object
    }

    private func ensureSuccess(_ json: [String: Any]) throws {
        let code = json["code"] as? Int ?? 0
        guard code == 0 else {
            let msg = json["msg"] as? String ?? "unknown error"
            throw IMChannelError.apiError(code: code, message: msg)
        }
    }

    private static func imageExtension(for mimeType: String?, data: Data) -> String {
        if let mime = mimeType?.lowercased() {
            if mime.contains("png") { return "png" }
            if mime.contains("jpeg") || mime.contains("jpg") { return "jpg" }
            if mime.contains("gif") { return "gif" }
            if mime.contains("webp") { return "webp" }
        }
        if data.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "png" }
        if data.starts(with: [0xFF, 0xD8, 0xFF]) { return "jpg" }
        if data.starts(with: [0x47, 0x49, 0x46]) { return "gif" }
        return "png"
    }

    private static func buildImageUploadMultipartBody(
        boundary: String,
        imageType: String,
        fileName: String,
        mimeType: String,
        fileData: Data
    ) -> Data {
        var body = Data()
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"image_type\"\r\n\r\n".utf8))
        body.append(Data("\(imageType)\r\n".utf8))
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"image\"; filename=\"\(fileName)\"\r\n".utf8))
        body.append(Data("Content-Type: \(mimeType)\r\n\r\n".utf8))
        body.append(fileData)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        return body
    }

    private static func sanitizedMultipartFileName(_ raw: String) -> String {
        let base = sanitizedFileName(raw, fallback: "image.png")
        return base
            .replacingOccurrences(of: "\"", with: "_")
            .replacingOccurrences(of: "\r", with: "_")
            .replacingOccurrences(of: "\n", with: "_")
    }

    private static func sanitizedFileName(_ raw: String, fallback: String) -> String {
        let base = URL(fileURLWithPath: raw).lastPathComponent
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if base.isEmpty || base == "." || base == ".." {
            return fallback
        }
        return base
    }
}
