import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI
import UIKit

/// 把长期 Bot 主会话（含头像）写给分享与控制中心扩展，并在发消息时登记到系统的分享推荐
@MainActor
enum ConversationShortcuts {
    /// 按各连接顺序与侧栏顺序保存全部长期 Bot；未加载快照的连接保留原记录，已删除的 Bot 与历史泄漏的非主会话推荐一并清理
    static func save(connections: [ServerConnection<ConversationModels>]) {
        let existing = SharedStore.conversations()
        let activeIds = Set(connections.map(\.id))
        let loaded = connections.filter { $0.session.mirror.hasLoadedSnapshot }
        let loadedIds = Set(loaded.map(\.id))
        var items: [ConversationShortcut] = []
        for connection in loaded {
            let mirror = connection.session.mirror
            items += mirror.railIds.compactMap(mirror.target(for:))
                .filter(ShareDonationPolicy.isEligible)
                .map { shortcut(for: $0, serverId: connection.id, remoteFiles: connection.session.remoteFiles) }
        }
        let preserved = existing.filter { item in
            guard let serverId = item.serverId else { return false }
            return activeIds.contains(serverId) && !loadedIds.contains(serverId)
        }
        let next = preserved + items
        let nextKeys = Set(next.map(\.shortcutKey))
        let shortcutsByKey = Dictionary(items.map { ($0.shortcutKey, $0) }, uniquingKeysWith: { first, _ in first })
        let storedDonated = UserDefaults.standard.dictionary(forKey: donatedMessagesKey) as? [String: String] ?? [:]
        // 统一按全量复合键裁剪：覆盖已删 Bot、已移除服务器与历史泄漏的项目/非主会话推荐，不误删未加载快照的活跃服务器
        let reconciled = ShareDonationPolicy.reconcile(
            existingShortcutKeys: Set(existing.map(\.shortcutKey)),
            donatedMessages: storedDonated,
            validKeys: nextKeys,
            activeServerIds: activeIds,
            loadedServerIds: loadedIds
        )
        SharedStore.saveConversations(next)
        MessageDonation.forget(reconciled.forgetKeys)
        donateNewUserMessages(
            loaded,
            shortcutsByKey: shortcutsByKey,
            donated: reconciled.prunedDonated,
            hadChanges: reconciled.prunedDonated != storedDonated
        )
    }

    /// 已登记给系统的「会话 → 用户最近一条消息 id」，每条消息只登记一次（v3：升级复合键标识后重登一次）
    private static let donatedMessagesKey = "donatedUserMessageIds_v3"

    /// 仅把全局长期 Bot 主会话的新消息登记给系统，分享面板顶部据此推荐这些 Bot；
    /// 自定义图片头像尚未完成内存解码时本次不记录任务 ID，待切后台或下次保存时以真实头像补登
    private static func donateNewUserMessages(
        _ connections: [ServerConnection<ConversationModels>],
        shortcutsByKey: [String: ConversationShortcut],
        donated initial: [String: String],
        hadChanges: Bool
    ) {
        var donated = initial
        var changed = hadChanges
        for connection in connections {
            let mirror = connection.session.mirror
            for (conversationId, taskId) in mirror.latestUserMessageIds {
                guard let target = mirror.target(for: conversationId),
                      ShareDonationPolicy.isEligible(target) else { continue }
                let key = "\(connection.id)|\(conversationId)"
                guard donated[key] != taskId else { continue }
                guard isAvatarReady(for: target.bot, remoteFiles: connection.session.remoteFiles) else { continue }
                let item = shortcutsByKey[key] ?? shortcut(for: target, serverId: connection.id, remoteFiles: connection.session.remoteFiles)
                MessageDonation.donate(item)
                donated[key] = taskId
                changed = true
            }
        }
        if changed { UserDefaults.standard.set(donated, forKey: donatedMessagesKey) }
    }

    static func donate(_ target: ChatTarget, serverId: String, remoteFiles: RemoteFiles) {
        guard ShareDonationPolicy.isEligible(target) else { return }
        MessageDonation.donate(shortcut(for: target, serverId: serverId, remoteFiles: remoteFiles))
    }

    /// 自定义图片头像是否已在内存缓存就绪（未就绪时触发后台解码，避免登记首字占位头像后不再重登）
    private static func isAvatarReady(for bot: Bot, remoteFiles: RemoteFiles) -> Bool {
        guard let path = bot.avatar, path.hasPrefix("/") else { return true }
        let scale = UITraitCollection.current.displayScale
        let pixels = BotAvatarImages.maxPixelSize(forPointSize: DS.Avatar.xl, scale: scale)
        return RemoteMedia.cachedImage(at: path, remoteFiles: remoteFiles, maxPixelSize: pixels) != nil
    }

    private static func shortcut(
        for target: ChatTarget,
        serverId: String,
        remoteFiles: RemoteFiles
    ) -> ConversationShortcut {
        let size = DS.Avatar.xl
        let scale = UITraitCollection.current.displayScale
        let avatar = BotAvatar(bot: target.bot, size: size)
            .environment(\.remoteFiles, remoteFiles)
            .environment(\.displayScale, scale)
        let renderer = ImageRenderer(content: avatar)
        renderer.scale = scale
        return ConversationShortcut(
            id: target.id,
            name: target.bot.name,
            avatar: renderer.uiImage?.pngData(),
            serverId: serverId
        )
    }
}
