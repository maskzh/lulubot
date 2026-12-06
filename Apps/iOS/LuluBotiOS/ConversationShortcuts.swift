import LuluBotClient
import LuluBotDesign
import SwiftUI
import UIKit

/// 把会话（含头像）写给分享与控制中心扩展，并在发消息时登记到系统的分享推荐
@MainActor
enum ConversationShortcuts {
    /// 按侧栏顺序保存全部会话；已删除的会话同时从分享推荐中移除
    static func save(_ mirror: EngineMirror) {
        let items = mirror.railIds.compactMap(mirror.target(for:)).map { shortcut(for: $0, mirror: mirror) }
        let removed = Set(SharedStore.conversations().map(\.id)).subtracting(items.map(\.id))
        SharedStore.saveConversations(items)
        MessageDonation.forget(Array(removed))
        donateNewUserMessages(mirror)
    }

    /// 已登记给系统的「会话 → 用户最近一条消息 id」，每条消息只登记一次（v2：升级 intent 构造后重登一次）
    private static let donatedMessagesKey = "donatedUserMessageIds_v2"

    /// 用户新发的消息（在 Mac 还是手机上发的都算）登记给系统，分享面板顶部据此推荐这些会话
    private static func donateNewUserMessages(_ mirror: EngineMirror) {
        var donated = UserDefaults.standard.dictionary(forKey: donatedMessagesKey) as? [String: String] ?? [:]
        for (conversationId, taskId) in mirror.latestUserMessageIds where donated[conversationId] != taskId {
            guard let target = mirror.target(for: conversationId) else { continue }
            donate(target, mirror: mirror)
            donated[conversationId] = taskId
        }
        UserDefaults.standard.set(donated, forKey: donatedMessagesKey)
    }

    static func donate(_ target: ChatTarget, mirror: EngineMirror) {
        MessageDonation.donate(shortcut(for: target, mirror: mirror))
    }

    private static func shortcut(for target: ChatTarget, mirror: EngineMirror) -> ConversationShortcut {
        let size = DS.Avatar.xl
        let avatar: AnyView = switch target {
        case .bot(let bot): AnyView(BotAvatar(bot: bot, size: size))
        case .group: AnyView(GroupAvatar(members: mirror.members(of: target), size: size))
        }
        let renderer = ImageRenderer(content: avatar)
        renderer.scale = UITraitCollection.current.displayScale
        return ConversationShortcut(id: target.id, name: target.name, isGroup: target.group != nil, avatar: renderer.uiImage?.pngData())
    }
}
