import Intents

/// 发消息后向系统登记一次「发消息」互动（同「信息」App）：分享面板顶部据此推荐会话并显示头像
enum MessageDonation {
    static func donate(_ conversation: ConversationShortcut) {
        let image = conversation.avatar.map { INImage(imageData: $0) }
        let intent: INSendMessageIntent
        if conversation.isGroup {
            intent = INSendMessageIntent(
                recipients: nil, outgoingMessageType: .outgoingMessageText, content: nil,
                speakableGroupName: INSpeakableString(spokenPhrase: conversation.name),
                conversationIdentifier: conversation.id, serviceName: nil, sender: nil, attachments: nil
            )
            if let image { intent.setImage(image, forParameterNamed: \.speakableGroupName) }
        } else {
            let recipient = INPerson(
                personHandle: INPersonHandle(value: conversation.id, type: .unknown), nameComponents: nil,
                displayName: conversation.name, image: image, contactIdentifier: nil, customIdentifier: conversation.id
            )
            intent = INSendMessageIntent(
                recipients: [recipient], outgoingMessageType: .outgoingMessageText, content: nil,
                speakableGroupName: nil, conversationIdentifier: conversation.id, serviceName: nil, sender: nil, attachments: nil
            )
        }
        let interaction = INInteraction(intent: intent, response: nil)
        interaction.direction = .outgoing
        interaction.groupIdentifier = conversation.id
        interaction.donate(completion: nil)
    }

    /// 已删除的会话不再出现在分享推荐里
    static func forget(_ conversationIds: [String]) {
        guard !conversationIds.isEmpty else { return }
        INInteraction.delete(with: conversationIds) { _ in }
    }
}
