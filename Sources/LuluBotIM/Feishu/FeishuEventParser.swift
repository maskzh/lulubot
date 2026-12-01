import Foundation
import LuluBotCore

/// 解析后的飞书入站消息原始结构（下载图片前的纯数据，便于单元测试）
public struct FeishuParsedMessage: Equatable, Sendable {
    public let eventId: String?
    public let messageId: String
    public let chatId: String
    public let chatType: IMChatType
    public let senderId: String
    public let text: String
    public let imageKeys: [String]

    public init(
        eventId: String? = nil,
        messageId: String,
        chatId: String,
        chatType: IMChatType,
        senderId: String,
        text: String,
        imageKeys: [String] = []
    ) {
        self.eventId = eventId
        self.messageId = messageId
        self.chatId = chatId
        self.chatType = chatType
        self.senderId = senderId
        self.text = text
        self.imageKeys = imageKeys
    }
}

/// 飞书事件 JSON 解析器（支持 im.message.receive_v1 的 text / post / image 与群聊 @Bot 判定）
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
        let (rawText, rawImageKeys) = extractContent(messageType: messageType, content: rawContent)

        let cleanedText = stripMentionPlaceholders(rawText, mentions: mentions)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let imageKeys = policy.receiveImages ? rawImageKeys : []

        guard !cleanedText.isEmpty || !imageKeys.isEmpty else { return nil }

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
            imageKeys: imageKeys
        )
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

    private static func extractContent(messageType: String, content: String) -> (text: String, imageKeys: [String]) {
        guard let data = content.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ("", [])
        }

        switch messageType {
        case "text":
            return (json["text"] as? String ?? "", [])

        case "image":
            if let key = json["image_key"] as? String, !key.isEmpty {
                return ("", [key])
            }
            return ("", [])

        case "post":
            return extractPostContent(json)

        default:
            return ("", [])
        }
    }

    private static func extractPostContent(_ json: [String: Any]) -> (text: String, imageKeys: [String]) {
        // 飞书 post 可能是直接的 {title, content}，也可能包了一层语言键 {zh_cn: {title, content}}
        let localeBody: [String: Any]
        if json["content"] != nil {
            localeBody = json
        } else if let zh = json["zh_cn"] as? [String: Any] {
            localeBody = zh
        } else if let en = json["en_us"] as? [String: Any] {
            localeBody = en
        } else if let first = json.values.first(where: { $0 is [String: Any] }) as? [String: Any] {
            localeBody = first
        } else {
            return ("", [])
        }

        var lines: [String] = []
        var imageKeys: [String] = []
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
                    default:
                        break
                    }
                }
                let joined = lineParts.joined()
                if !joined.isEmpty { lines.append(joined) }
            }
        }
        return (lines.joined(separator: "\n"), imageKeys)
    }
}
