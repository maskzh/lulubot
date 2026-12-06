import Intents

/// 发消息后向系统登记一次「发消息」互动（同「信息」App）：分享面板顶部据此推荐会话并显示头像
enum MessageDonation {
    /// 登记到系统互动的服务名（品牌名固定，不依赖 LuluBotCore 以便 Widget 扩展共用本文件）
    private static let serviceName = "Lulu Bot"

    private static func makeInteraction(for conversation: ConversationShortcut) -> INInteraction {
        let image = conversation.avatar.map { INImage(imageData: $0) }
        // 无论单聊还是群聊都必须提供非空 recipients；对非系统通讯录里的虚拟会话，同时设置 speakableGroupName、serviceName 与图片，分享建议行才能稳定识别
        let recipient = INPerson(
            personHandle: INPersonHandle(value: conversation.id, type: .unknown),
            nameComponents: nil,
            displayName: conversation.name,
            image: image,
            contactIdentifier: nil,
            customIdentifier: conversation.id,
            isMe: false,
            suggestionType: .instantMessageAddress
        )
        let intent = INSendMessageIntent(
            recipients: [recipient],
            outgoingMessageType: .outgoingMessageText,
            content: nil,
            speakableGroupName: INSpeakableString(spokenPhrase: conversation.name),
            conversationIdentifier: conversation.id,
            serviceName: serviceName,
            sender: nil,
            attachments: nil
        )
        if let image { intent.setImage(image, forParameterNamed: \.speakableGroupName) }
        let interaction = INInteraction(intent: intent, response: nil)
        interaction.direction = .outgoing
        interaction.groupIdentifier = conversation.id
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

    /// 异步等待登记完成（分享扩展退出前调用，避免进程被挂起打断 XPC）
    static func donateAndWait(_ conversation: ConversationShortcut) async {
        let interaction = makeInteraction(for: conversation)
        do {
            try await interaction.donate()
        } catch {
            print("[MessageDonation] donateAndWait FAILED name=\(conversation.name): \(error)")
        }
    }

    /// 已删除的会话不再出现在分享推荐里
    static func forget(_ conversationIds: [String]) {
        guard !conversationIds.isEmpty else { return }
        INInteraction.delete(with: conversationIds) { _ in }
    }
}
