import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI
import UIKit

/// 把全局长期 Bot 主会话（含头像）写给分享与控制中心扩展，并在发消息时登记到系统分享推荐
@MainActor
enum ConversationShortcuts {
    /// 已登记给系统的「会话 → 用户最近一条消息 id」（v4：一次性清零旧推荐后只记长期 Bot 主会话）
    private static let donatedMessagesKey = "donatedUserMessageIds_v4"
    /// 标记是否已完成 v4 一次性系统推荐清零（清除旧版未入库 `UserDefaults` 的项目/子会话推荐）
    private static let donationResetDoneKey = "didResetShareDonations_v4"
    /// 需在清零完成后顺手移除的旧版本已捐献记录键名
    private static let legacyDonatedMessagesKeys = ["donatedUserMessageIds_v2", "donatedUserMessageIds_v3"]
    /// 是否正在异步执行 `INInteraction.deleteAll`
    private static var isResettingDonations = false
    /// 清零期间暂存的最新连接列表，清零完成后据此重登有效长期 Bot
    private static var pendingConnectionsAfterReset: [ServerConnection<ConversationModels>] = []

    /// 按各连接与侧栏顺序保存长期 Bot；未加载快照的连接保留原记录，已删除的 Bot 从分享推荐中移除
    static func save(connections: [ServerConnection<ConversationModels>]) {
        let existing = SharedStore.conversations()
        let activeIds = Set(connections.map(\.id))
        let loaded = connections.filter { $0.session.mirror.hasLoadedSnapshot }
        let loadedIds = Set(loaded.map(\.id))
        var items: [ConversationShortcut] = []
        for connection in loaded {
            let mirror = connection.session.mirror
            items += mirror.railIds.compactMap(mirror.target(for:))
                .filter(ShareTargetResolver.isShareSuggestionEligible)
                .map { shortcut(for: $0, serverId: connection.id, remoteFiles: connection.session.remoteFiles) }
        }
        let preserved = existing.filter { item in
            guard let serverId = item.serverId else { return false }
            return activeIds.contains(serverId) && !loadedIds.contains(serverId)
        }
        let next = preserved + items
        let nextKeys = Set(next.map(\.shortcutKey))
        SharedStore.saveConversations(next)
        guard UserDefaults.standard.bool(forKey: donationResetDoneKey) else {
            resetAllDonationsAndResave(connections: connections)
            return
        }
        let removed = Set(existing.map(\.shortcutKey)).subtracting(nextKeys)
        MessageDonation.forget(Array(removed))
        donateNewUserMessages(loaded)
    }

    private static func resetAllDonationsAndResave(connections: [ServerConnection<ConversationModels>]) {
        pendingConnectionsAfterReset = connections
        guard !isResettingDonations else { return }
        isResettingDonations = true
        MessageDonation.forgetAll { succeeded in
            Task { @MainActor in
                isResettingDonations = false
                let latest = pendingConnectionsAfterReset
                pendingConnectionsAfterReset = []
                guard succeeded else { return }
                let defaults = UserDefaults.standard
                defaults.set(true, forKey: donationResetDoneKey)
                defaults.removeObject(forKey: donatedMessagesKey)
                for key in legacyDonatedMessagesKeys { defaults.removeObject(forKey: key) }
                save(connections: latest)
            }
        }
    }

    private static func donateNewUserMessages(_ connections: [ServerConnection<ConversationModels>]) {
        var donated = UserDefaults.standard.dictionary(forKey: donatedMessagesKey) as? [String: String] ?? [:]
        var changed = false
        for connection in connections {
            let mirror = connection.session.mirror
            for (conversationId, taskId) in mirror.latestUserMessageIds {
                guard let target = mirror.target(for: conversationId),
                      ShareTargetResolver.isShareSuggestionEligible(target) else { continue }
                let key = "\(connection.id)|\(conversationId)"
                guard donated[key] != taskId else { continue }
                MessageDonation.donate(shortcut(for: target, serverId: connection.id, remoteFiles: connection.session.remoteFiles))
                donated[key] = taskId
                changed = true
            }
        }
        if changed { UserDefaults.standard.set(donated, forKey: donatedMessagesKey) }
    }

    static func donate(_ target: ChatTarget, serverId: String, remoteFiles: RemoteFiles) {
        guard UserDefaults.standard.bool(forKey: donationResetDoneKey),
              ShareTargetResolver.isShareSuggestionEligible(target) else { return }
        MessageDonation.donate(shortcut(for: target, serverId: serverId, remoteFiles: remoteFiles))
    }

    private static func shortcut(
        for target: ChatTarget,
        serverId: String,
        remoteFiles: RemoteFiles
    ) -> ConversationShortcut {
        let scale = UITraitCollection.current.displayScale
        let avatar = BotAvatar(bot: target.bot, size: DS.Avatar.xl)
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
