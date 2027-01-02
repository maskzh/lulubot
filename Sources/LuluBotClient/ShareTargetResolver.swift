import Foundation
import LuluBotCore

/// 解析分享内容应落到哪个会话：优先分享面板点选会话，其次最近打开的可写会话，最后回退到首个长期 Bot 或首个可运行项目会话
public enum ShareTargetResolver {
    /// 结合引擎镜像解析分享目标会话：仅允许可写且非系统后台的用户会话（涵盖单聊主会话、非主会话、活跃项目会话与可写草稿）；
    /// 优先级：分享面板点选会话 → 最近打开会话 → 首个长期 Bot 主会话 → 首个可运行项目会话
    @MainActor
    public static func resolve(
        preferredId: String?,
        lastOpenedId: String?,
        in mirror: EngineMirror
    ) -> ChatTarget? {
        if let preferredId, let target = writableTarget(for: preferredId, in: mirror) {
            return target
        }
        if let lastOpenedId, let target = writableTarget(for: lastOpenedId, in: mirror) {
            return target
        }
        if let fallback = mirror.railIds.compactMap({ writableTarget(for: $0, in: mirror) }).first {
            return fallback
        }
        return mirror.runnableThreads.compactMap(mirror.target(for:)).first
    }

    /// 指定会话 ID 是否对应可接收分享内容的用户会话（排除只读归档/已关闭会话、系统后台会话与无真实会话的项目角色兜底）
    @MainActor
    private static func writableTarget(for id: String, in mirror: EngineMirror) -> ChatTarget? {
        guard let target = mirror.target(for: id),
              !(target.bot.projectId != nil && target.thread.projectId == nil),
              mirror.isThreadWritable(target.thread),
              !target.thread.isSystemBackground else {
            return nil
        }
        return target
    }
}

/// 系统分享推荐（INSendMessageIntent）的捐献范围与过期键回收策略
public enum ShareDonationPolicy {
    /// 仅全局长期 Bot 的默认主会话参与系统分享推荐；项目会话、单聊非主会话与后台会话不捐献，避免同名重复与关闭后残留
    public static func isEligible(_ target: ChatTarget) -> Bool {
        target.thread.isDefault && target.thread.projectId == nil && target.bot.projectId == nil
    }

    /// 结合当前有效快捷方式键集合，计算需要从系统推荐中遗忘的过期键并裁剪已捐献记录字典：
    /// 已加载快照或已移除的服务器一律清理不在 `validKeys` 中的历史键；尚未加载快照的活跃服务器原样保留避免误删
    public static func reconcile(
        existingShortcutKeys: Set<String>,
        donatedMessages: [String: String],
        validKeys: Set<String>,
        activeServerIds: Set<String>,
        loadedServerIds: Set<String>
    ) -> (forgetKeys: [String], prunedDonated: [String: String]) {
        var forget = existingShortcutKeys.subtracting(validKeys)
        var pruned: [String: String] = [:]
        for (key, taskId) in donatedMessages {
            let serverId = ConversationRef(rawValue: key)?.serverId
            let isUnloadedActiveServer = serverId.map {
                activeServerIds.contains($0) && !loadedServerIds.contains($0)
            } ?? false
            if isUnloadedActiveServer || validKeys.contains(key) {
                pruned[key] = taskId
            } else {
                forget.insert(key)
            }
        }
        return (forget.sorted(), pruned)
    }
}

/// 从分享面板顶部点选的 Bot 建议里解析目标会话：优先会话标识，其次第一个收件人
public enum ShareIntentTarget {
    public static func conversationId(conversationIdentifier: String?, recipientIdentifiers: [String]) -> String? {
        let candidates = [conversationIdentifier] + recipientIdentifiers.map(Optional.some)
        return candidates.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty })
    }
}
