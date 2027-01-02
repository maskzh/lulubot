import Intents

/// 发消息后向系统登记一次「发消息」互动（同「信息」App）：分享面板顶部据此推荐会话并显示头像
enum MessageDonation {
    /// 登记到系统互动的服务名（品牌名固定，不依赖 LuluBotCore 以便 Widget 扩展共用本文件）
    private static let serviceName = "Lulu Bot"

    private static func makeInteraction(for conversation: ConversationShortcut) -> INInteraction {
        let key = conversation.shortcutKey
        let image = conversation.avatar.map { INImage(imageData: $0) }
        // 必须提供非空 recipients；对非系统通讯录里的虚拟会话，同时设置 speakableGroupName、serviceName 与图片，分享建议行才能稳定识别
        let recipient = INPerson(
            personHandle: INPersonHandle(value: key, type: .unknown),
            nameComponents: nil,
            displayName: conversation.name,
            image: image,
            contactIdentifier: nil,
            customIdentifier: key,
            isMe: false,
            suggestionType: .instantMessageAddress
        )
        let intent = INSendMessageIntent(
            recipients: [recipient],
            outgoingMessageType: .outgoingMessageText,
            content: nil,
            speakableGroupName: INSpeakableString(spokenPhrase: conversation.name),
            conversationIdentifier: key,
            serviceName: serviceName,
            sender: nil,
            attachments: nil
        )
        if let image { intent.setImage(image, forParameterNamed: \.speakableGroupName) }
        let interaction = INInteraction(intent: intent, response: nil)
        interaction.direction = .outgoing
        interaction.groupIdentifier = key
        return interaction
    }

    static func donate(_ conversation: ConversationShortcut) {
        let interaction = makeInteraction(for: conversation)
        interaction.donate { error in
            if let error {
                print("[MessageDonation] donate failed for \(conversation.name): \(error.localizedDescription)")
            }
        }
    }

    /// 已删除或不再参与推荐的会话从系统分享推荐里移除（登记时写入的是 `groupIdentifier`，必须逐个调按组删除的重载）
    static func forget(_ groupIdentifiers: [String]) {
        for groupIdentifier in groupIdentifiers {
            INInteraction.delete(with: groupIdentifier) { error in
                if let error {
                    print("[MessageDonation] forget failed for \(groupIdentifier): \(error.localizedDescription)")
                }
            }
        }
    }

    /// 一次性清空本 App 登记给系统的全部互动（用于清除旧版未记入 `UserDefaults` 的项目/子会话残留推荐）
    static func forgetAll(completion: @escaping @Sendable (Bool) -> Void) {
        INInteraction.deleteAll { error in
            if let error {
                print("[MessageDonation] deleteAll failed: \(error.localizedDescription)")
                completion(false)
                return
            }
            completion(true)
        }
    }
}
