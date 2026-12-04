import Foundation
import LuluBotCore

/// 飞书文件/音视频消息附件元信息
public struct FeishuFileAttachment: Equatable, Sendable {
    public let fileKey: String
    public let fileName: String
    public let kind: IMIncomingAttachment.Kind

    public init(fileKey: String, fileName: String, kind: IMIncomingAttachment.Kind = .file) {
        self.fileKey = fileKey
        self.fileName = fileName
        self.kind = kind
    }
}

/// 解析后的飞书入站消息原始结构（下载资源前的纯数据，便于单元测试）
public struct FeishuParsedMessage: Equatable, Sendable {
    public let eventId: String?
    public let messageId: String
    public let chatId: String
    public let chatType: IMChatType
    public let senderId: String
    public let text: String
    public let imageKeys: [String]
    public let files: [FeishuFileAttachment]

    public init(
        eventId: String? = nil,
        messageId: String,
        chatId: String,
        chatType: IMChatType,
        senderId: String,
        text: String,
        imageKeys: [String] = [],
        files: [FeishuFileAttachment] = []
    ) {
        self.eventId = eventId
        self.messageId = messageId
        self.chatId = chatId
        self.chatType = chatType
        self.senderId = senderId
        self.text = text
        self.imageKeys = imageKeys
        self.files = files
    }
}

/// 飞书事件 JSON 解析器（支持 im.message.receive_v1 的 text / post / image / file / interactive 与群聊 @Bot 判定）
public enum FeishuEventParser {
    /// 解析飞书事件载荷；忽略非消息事件、机器人自发消息以及不符合渠道策略的消息
    public static func parse(
        eventData: Data,
        botOpenId: String,
        policy: IMChannelPolicy
    ) -> FeishuParsedMessage? {
        guard let root = try? JSONSerialization.jsonObject(with: eventData) as? [String: Any],
              let header = root["header"] as? [String: Any],
              header["event_type"] as? String == "im.message.receive_v1",
              let event = root["event"] as? [String: Any],
              let message = event["message"] as? [String: Any] else {
            return nil
        }

        let sender = event["sender"] as? [String: Any] ?? [:]
        // 忽略应用/机器人发出的消息，避免循环触发
        if (sender["sender_type"] as? String) == "app" {
            return nil
        }

        guard let messageId = message["message_id"] as? String, !messageId.isEmpty,
              let chatId = message["chat_id"] as? String, !chatId.isEmpty else {
            return nil
        }

        let rawChatType = message["chat_type"] as? String ?? "p2p"
        let chatType: IMChatType = rawChatType == "group" ? .group : .direct

        let mentions = message["mentions"] as? [[String: Any]] ?? []
        if chatType == .group {
            guard policy.chatScope == .directAndGroupMention else { return nil }
            guard isBotMentioned(mentions: mentions, botOpenId: botOpenId) else { return nil }
        }

        let messageType = message["message_type"] as? String ?? ""
        let rawContent = message["content"] as? String ?? ""
        let (rawText, rawImageKeys, files) = extractContent(messageType: messageType, content: rawContent)

        let cleanedText = stripMentionPlaceholders(rawText, mentions: mentions)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let imageKeys = policy.receiveImages ? rawImageKeys : []

        guard !cleanedText.isEmpty || !imageKeys.isEmpty || !files.isEmpty else { return nil }

        let senderIdMap = sender["sender_id"] as? [String: Any] ?? [:]
        let senderId = (senderIdMap["open_id"] as? String)
            ?? (senderIdMap["user_id"] as? String)
            ?? ""

        return FeishuParsedMessage(
            eventId: header["event_id"] as? String,
            messageId: messageId,
            chatId: chatId,
            chatType: chatType,
            senderId: senderId,
            text: cleanedText,
            imageKeys: imageKeys,
            files: files
        )
    }

    /// 飞书卡片回调事件类型常量
    public static let cardActionEventType = "card.action.trigger"

    /// 判断事件载荷是否为飞书卡片交互回调（card.action.trigger）
    public static func isCardActionEvent(_ eventData: Data) -> Bool {
        guard let root = try? JSONSerialization.jsonObject(with: eventData) as? [String: Any],
              let header = root["header"] as? [String: Any] else {
            return false
        }
        return header["event_type"] as? String == cardActionEventType
    }

    /// 解析飞书长连接卡片回调（card.action.trigger），提取按钮载荷与表单值并还原为标准 A2UI 数据字典
    public static func parseCardAction(eventData: Data, channelId: String) -> IMCardActionEvent? {
        guard let root = try? JSONSerialization.jsonObject(with: eventData) as? [String: Any],
              let header = root["header"] as? [String: Any],
              header["event_type"] as? String == cardActionEventType,
              let event = root["event"] as? [String: Any],
              let action = event["action"] as? [String: Any],
              let value = action["value"] as? [String: Any] else {
            return nil
        }

        guard let surfaceId = value[A2UIFeishuTranslator.callbackKeySurfaceId] as? String, !surfaceId.isEmpty,
              let botId = value[A2UIFeishuTranslator.callbackKeyBotId] as? String, !botId.isEmpty,
              let actionName = value[A2UIFeishuTranslator.callbackKeyAction] as? String, !actionName.isEmpty else {
            return nil
        }

        let mode = (value[A2UIFeishuTranslator.callbackKeyMode] as? String)
            .flatMap(BotSurface.Mode.init(rawValue:))

        var context: [String: A2UIValue]?
        if let rawContext = value[A2UIFeishuTranslator.callbackKeyContext] as? [String: Any],
           !rawContext.isEmpty,
           case .object(let converted) = A2UIValue(foundationObject: rawContext) {
            context = converted
        }

        var formData: [String: A2UIValue]?
        if let rawForm = action["form_value"] as? [String: Any], !rawForm.isEmpty {
            let restored = restoreFormData(from: rawForm)
            if !restored.isEmpty {
                formData = restored
            }
        }

        let eventContext = event["context"] as? [String: Any]
        let messageId = (eventContext?["open_message_id"] as? String)
            ?? (event["open_message_id"] as? String)
            ?? ""
        let chatId = (eventContext?["open_chat_id"] as? String)
            ?? (event["open_chat_id"] as? String)
            ?? ""
        let operatorObj = event["operator"] as? [String: Any]
        let operatorOpenId = (operatorObj?["open_id"] as? String)
            ?? (operatorObj?["user_id"] as? String)
            ?? ""

        return IMCardActionEvent(
            channelId: channelId,
            channelKind: .feishu,
            surfaceId: surfaceId,
            botId: botId,
            actionName: actionName,
            mode: mode,
            context: context,
            formData: formData,
            messageId: messageId,
            chatId: chatId,
            operatorOpenId: operatorOpenId
        )
    }

    /// 将 IMCardActionResponse 编码为飞书卡片回调 ACK 的业务响应 JSON（包含 toast 与可选 raw card 2.0）
    public static func encodeCardActionResponse(_ response: IMCardActionResponse) -> Data? {
        var payload: [String: Any] = [
            "toast": [
                "type": response.toastType,
                "content": response.toastContent
            ]
        ]
        if let surface = response.updatedSurface {
            payload["card"] = [
                "type": "raw",
                "data": A2UIFeishuTranslator.translateToObject(surface)
            ]
        }
        return try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    }

    /// 将飞书 form_value 扁平字典还原为标准 A2UI 数据字典（支持 "a/b" 路径展开为嵌套对象）
    private static func restoreFormData(from formValue: [String: Any]) -> [String: A2UIValue] {
        var root: [String: A2UIValue] = [:]
        for (rawKey, rawVal) in formValue {
            guard let converted = A2UIValue(foundationObject: rawVal) else { continue }
            let segments = rawKey.split(separator: "/").map(String.init)
            guard !segments.isEmpty else { continue }
            insertValue(converted, at: segments, into: &root)
        }
        return root
    }

    private static func insertValue(
        _ value: A2UIValue,
        at segments: [String],
        into dict: inout [String: A2UIValue]
    ) {
        guard let head = segments.first else { return }
        if segments.count == 1 {
            dict[head] = value
            return
        }
        var child: [String: A2UIValue]
        if case .object(let existing) = dict[head] {
            child = existing
        } else {
            child = [:]
        }
        insertValue(value, at: Array(segments.dropFirst()), into: &child)
        dict[head] = .object(child)
    }

    private static func isBotMentioned(mentions: [[String: Any]], botOpenId: String) -> Bool {
        guard !mentions.isEmpty else { return false }
        if botOpenId.isEmpty {
            return true
        }
        return mentions.contains { mention in
            guard let id = mention["id"] as? [String: Any] else { return false }
            return (id["open_id"] as? String) == botOpenId
        }
    }

    private static func stripMentionPlaceholders(_ text: String, mentions: [[String: Any]]) -> String {
        var result = text
        for mention in mentions {
            if let key = mention["key"] as? String, !key.isEmpty {
                result = result.replacingOccurrences(of: key, with: "")
            }
        }
        return result
    }

    private static func extractContent(
        messageType: String,
        content: String
    ) -> (text: String, imageKeys: [String], files: [FeishuFileAttachment]) {
        guard let data = content.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ("", [], [])
        }

        switch messageType {
        case "text":
            return (json["text"] as? String ?? "", [], [])

        case "image":
            if let key = json["image_key"] as? String, !key.isEmpty {
                return ("", [key], [])
            }
            return ("", [], [])

        case "file":
            if let key = json["file_key"] as? String, !key.isEmpty {
                let rawName = (json["file_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let fileName = rawName.isEmpty ? key : rawName
                return ("", [], [FeishuFileAttachment(fileKey: key, fileName: fileName, kind: .file)])
            }
            return ("", [], [])

        case "media":
            if let key = json["file_key"] as? String, !key.isEmpty {
                let rawName = (json["file_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let fileName = rawName.isEmpty ? "\(key).mp4" : rawName
                return ("", [], [FeishuFileAttachment(fileKey: key, fileName: fileName, kind: .video)])
            }
            return ("", [], [])

        case "audio":
            if let key = json["file_key"] as? String, !key.isEmpty {
                let rawName = (json["file_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let fileName = rawName.isEmpty ? "\(key).opus" : rawName
                return ("", [], [FeishuFileAttachment(fileKey: key, fileName: fileName, kind: .audio)])
            }
            return ("", [], [])

        case "post":
            return extractPostContent(json)

        case "interactive":
            let (text, images) = extractInteractiveContent(json)
            return (text, images, [])

        default:
            return ("", [], [])
        }
    }

    /// 提取飞书交互卡片（interactive）中的可读文本与图片：
    /// 同时兼容事件推送的降级格式（title + 二维 elements）与卡片 Schema 1.0/2.0 结构
    private static func extractInteractiveContent(_ json: [String: Any]) -> (text: String, imageKeys: [String]) {
        var lines: [String] = []
        var imageKeys: [String] = []

        if let title = json["title"] as? String, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.append(title.trimmingCharacters(in: .whitespacesAndNewlines))
        } else if let header = json["header"] as? [String: Any] {
            if let titleObj = header["title"] as? [String: Any],
               let content = (titleObj["content"] as? String ?? titleObj["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !content.isEmpty {
                lines.append(content)
            } else if let titleText = header["title"] as? String,
                      !titleText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                lines.append(titleText.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }

        // 事件推送常见格式：elements 为二维数组 [[element]]
        if let rows = json["elements"] as? [[[String: Any]]] {
            appendRichParagraphs(rows, lines: &lines, imageKeys: &imageKeys)
        } else if let flatElements = json["elements"] as? [[String: Any]] {
            appendCardElements(flatElements, lines: &lines, imageKeys: &imageKeys)
        }

        // Schema 2.0：正文在 body.elements
        if let body = json["body"] as? [String: Any],
           let bodyElements = body["elements"] as? [[String: Any]] {
            appendCardElements(bodyElements, lines: &lines, imageKeys: &imageKeys)
        }

        return (lines.joined(separator: "\n"), imageKeys)
    }

    /// 解析二维富文本段落（post.content 与 interactive 降级 elements 共用）
    private static func appendRichParagraphs(
        _ paragraphs: [[[String: Any]]],
        lines: inout [String],
        imageKeys: inout [String]
    ) {
        for paragraph in paragraphs {
            var lineParts: [String] = []
            for element in paragraph {
                let tag = element["tag"] as? String ?? ""
                switch tag {
                case "text", "lark_md", "markdown":
                    if let text = (element["text"] as? String) ?? (element["content"] as? String) {
                        lineParts.append(text)
                    }
                case "a":
                    let text = element["text"] as? String ?? ""
                    let href = element["href"] as? String ?? ""
                    if !href.isEmpty && href != text {
                        lineParts.append(text.isEmpty ? href : "[\(text)](\(href))")
                    } else if !text.isEmpty {
                        lineParts.append(text)
                    }
                case "at":
                    if let name = element["user_name"] as? String, !name.isEmpty {
                        lineParts.append("@\(name)")
                    }
                case "img":
                    if let key = (element["image_key"] as? String) ?? (element["img_key"] as? String), !key.isEmpty {
                        imageKeys.append(key)
                    }
                case "button":
                    if let text = element["text"] as? String, !text.isEmpty {
                        lineParts.append("[\(text)]")
                    }
                default:
                    if let text = (element["text"] as? String) ?? (element["content"] as? String), !text.isEmpty {
                        lineParts.append(text)
                    }
                }
            }
            let joined = lineParts.joined().trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty { lines.append(joined) }
        }
    }

    /// 递归提取卡片 Schema 1.0/2.0 一维组件数组中的文字与图片
    private static func appendCardElements(
        _ elements: [[String: Any]],
        lines: inout [String],
        imageKeys: inout [String]
    ) {
        for element in elements {
            let tag = element["tag"] as? String ?? ""
            switch tag {
            case "markdown", "lark_md", "plain_text":
                if let text = (element["content"] as? String) ?? (element["text"] as? String) {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { lines.append(trimmed) }
                }
            case "div":
                if let textObj = element["text"] as? [String: Any],
                   let content = (textObj["content"] as? String) ?? (textObj["text"] as? String) {
                    let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { lines.append(trimmed) }
                }
                if let fields = element["fields"] as? [[String: Any]] {
                    for field in fields {
                        if let textObj = field["text"] as? [String: Any],
                           let content = (textObj["content"] as? String) ?? (textObj["text"] as? String) {
                            let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !trimmed.isEmpty { lines.append(trimmed) }
                        }
                    }
                }
            case "img":
                if let key = (element["img_key"] as? String) ?? (element["image_key"] as? String), !key.isEmpty {
                    imageKeys.append(key)
                }
            case "note", "column_set", "column", "collapsible_panel":
                if let nested = element["elements"] as? [[String: Any]] {
                    appendCardElements(nested, lines: &lines, imageKeys: &imageKeys)
                }
                if let columns = element["columns"] as? [[String: Any]] {
                    appendCardElements(columns, lines: &lines, imageKeys: &imageKeys)
                }
            default:
                if let nested = element["elements"] as? [[String: Any]] {
                    appendCardElements(nested, lines: &lines, imageKeys: &imageKeys)
                }
            }
        }
    }

    private static func extractPostContent(_ json: [String: Any]) -> (text: String, imageKeys: [String], files: [FeishuFileAttachment]) {
        // 飞书 post 可能是直接的 {title, content, files}，也可能包了一层语言键 {zh_cn: {title, content, files}}
        let localeBody: [String: Any]
        let usedOuterAsLocale: Bool
        if json["content"] != nil {
            localeBody = json
            usedOuterAsLocale = true
        } else if let zh = json["zh_cn"] as? [String: Any] {
            localeBody = zh
            usedOuterAsLocale = false
        } else if let en = json["en_us"] as? [String: Any] {
            localeBody = en
            usedOuterAsLocale = false
        } else if let first = json.values.first(where: { $0 is [String: Any] }) as? [String: Any] {
            localeBody = first
            usedOuterAsLocale = false
        } else if json["files"] != nil {
            localeBody = json
            usedOuterAsLocale = true
        } else {
            return ("", [], [])
        }

        var lines: [String] = []
        var imageKeys: [String] = []
        var files: [FeishuFileAttachment] = []
        if let title = localeBody["title"] as? String, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.append(title)
        }
        if let paragraphs = localeBody["content"] as? [[[String: Any]]] {
            for paragraph in paragraphs {
                var lineParts: [String] = []
                for element in paragraph {
                    let tag = element["tag"] as? String ?? ""
                    switch tag {
                    case "text":
                        if let text = element["text"] as? String { lineParts.append(text) }
                    case "a":
                        let text = element["text"] as? String ?? ""
                        let href = element["href"] as? String ?? ""
                        if !href.isEmpty && href != text {
                            lineParts.append(text.isEmpty ? href : "[\(text)](\(href))")
                        } else if !text.isEmpty {
                            lineParts.append(text)
                        }
                    case "at":
                        if let name = element["user_name"] as? String, !name.isEmpty {
                            lineParts.append("@\(name)")
                        }
                    case "img":
                        if let key = element["image_key"] as? String, !key.isEmpty {
                            imageKeys.append(key)
                        }
                    case "media":
                        if let key = element["file_key"] as? String, !key.isEmpty {
                            let rawName = (element["file_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                            let fileName = rawName.isEmpty ? "\(key).mp4" : rawName
                            files.append(FeishuFileAttachment(fileKey: key, fileName: fileName, kind: .video))
                        }
                    case "file":
                        if let key = element["file_key"] as? String, !key.isEmpty {
                            let rawName = (element["file_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                            let fileName = rawName.isEmpty ? key : rawName
                            files.append(FeishuFileAttachment(fileKey: key, fileName: fileName, kind: .file))
                        }
                    default:
                        break
                    }
                }
                let joined = lineParts.joined()
                if !joined.isEmpty { lines.append(joined) }
            }
        }
        // 解析顶层 files 数组（飞书客户端发送「文本 + 文件」post 时附件位于此字段）
        let topLevelFiles = (localeBody["files"] as? [[String: Any]])
            ?? (usedOuterAsLocale ? nil : json["files"] as? [[String: Any]])
        if let topLevelFiles {
            var seenFileKeys = Set(files.map(\.fileKey))
            for item in topLevelFiles {
                if (item["is_folder"] as? Bool) == true { continue }
                guard let key = item["file_key"] as? String, !key.isEmpty else { continue }
                guard seenFileKeys.insert(key).inserted else { continue }
                let rawName = (item["file_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let fileName = rawName.isEmpty ? key : rawName
                files.append(FeishuFileAttachment(fileKey: key, fileName: fileName, kind: .file))
            }
        }
        return (lines.joined(separator: "\n"), imageKeys, files)
    }
}
