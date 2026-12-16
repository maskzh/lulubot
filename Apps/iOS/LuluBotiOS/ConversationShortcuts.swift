import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI
import UIKit

/// 把会话（含头像）写给分享与控制中心扩展，并在发消息时登记到系统的分享推荐
@MainActor
enum ConversationShortcuts {
    /// 按各连接顺序与侧栏顺序保存全部会话；未加载快照的连接保留原记录，已删除的会话同时从分享推荐中移除
    static func save(connections: [ServerConnection<ConversationModels>]) {
        let existing = SharedStore.conversations()
        let activeIds = Set(connections.map(\.id))
        let loaded = connections.filter { $0.session.mirror.hasLoadedSnapshot }
        let loadedIds = Set(loaded.map(\.id))
        var items: [ConversationShortcut] = []
        for connection in loaded {
            let mirror = connection.session.mirror
            items += mirror.railIds.compactMap(mirror.target(for:)).map {
                shortcut(for: $0, mirror: mirror, serverId: connection.id)
            }
        }
        let preserved = existing.filter { item in
            guard let serverId = item.serverId else { return false }
            return activeIds.contains(serverId) && !loadedIds.contains(serverId)
        }
        let next = preserved + items
        let nextKeys = Set(next.map(\.shortcutKey))
        // 按全量复合键差集清理：同时覆盖单会话删除与整台服务器移除，不误删未加载快照的同 ID 会话
        let removed = Set(existing.map(\.shortcutKey)).subtracting(nextKeys)
        SharedStore.saveConversations(next)
        MessageDonation.forget(Array(removed))
        donateNewUserMessages(loaded)
    }

    /// 已登记给系统的「会话 → 用户最近一条消息 id」，每条消息只登记一次（v3：升级复合键标识后重登一次）
    private static let donatedMessagesKey = "donatedUserMessageIds_v3"

    /// 用户新发的消息（在 Mac 还是手机上发的都算）登记给系统，分享面板顶部据此推荐这些会话
    private static func donateNewUserMessages(_ connections: [ServerConnection<ConversationModels>]) {
        var donated = UserDefaults.standard.dictionary(forKey: donatedMessagesKey) as? [String: String] ?? [:]
        var changed = false
        for connection in connections {
            let mirror = connection.session.mirror
            for (conversationId, taskId) in mirror.latestUserMessageIds {
                let key = "\(connection.id)|\(conversationId)"
                guard donated[key] != taskId else { continue }
                guard let target = mirror.target(for: conversationId) else { continue }
                donate(target, mirror: mirror, serverId: connection.id)
                donated[key] = taskId
                changed = true
            }
        }
        if changed { UserDefaults.standard.set(donated, forKey: donatedMessagesKey) }
    }

    static func donate(_ target: ChatTarget, mirror: EngineMirror, serverId: String) {
        MessageDonation.donate(shortcut(for: target, mirror: mirror, serverId: serverId))
    }

    private static func shortcut(for target: ChatTarget, mirror: EngineMirror, serverId: String) -> ConversationShortcut {
        let size = DS.Avatar.xl
        let avatar: AnyView = switch target {
        case .bot(let bot): AnyView(BotAvatar(bot: bot, size: size))
        case .group: AnyView(GroupAvatar(members: mirror.members(of: target), size: size))
        }
        let renderer = ImageRenderer(content: avatar)
        renderer.scale = UITraitCollection.current.displayScale
        return ConversationShortcut(
            id: target.id,
            name: target.name,
            isGroup: target.group != nil,
            avatar: renderer.uiImage?.pngData(),
            serverId: serverId
        )
    }
}
