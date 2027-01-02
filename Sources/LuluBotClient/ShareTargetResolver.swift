import Foundation
import LuluBotCore

/// 分享目标会话的解析结果
public enum ShareTargetResolution: Equatable, Sendable {
    /// 命中可接收分享的用户会话
    case target(ChatTarget)
    /// 显式点选的顶部 Bot 建议已失效（不静默串线到其他会话，也不回队重试）
    case unavailablePreferred
    /// 当前服务器尚无任何可接收分享的会话（留在队列待就绪后处理）
    case noAvailableTarget
}

/// 分享目标会话解析与系统推荐资格判断
public enum ShareTargetResolver {
    /// 仅全局长期 Bot 的默认主会话允许参与系统分享推荐与顶部建议直达
    public static func isShareSuggestionEligible(_ target: ChatTarget) -> Bool {
        target.thread.isDefault && target.thread.projectId == nil && target.bot.projectId == nil
    }

    /// 结合引擎镜像解析分享目标会话：
    /// - 显式顶部 Bot 建议（`preferredId != nil`）：仅落到全局长期 Bot 主会话，失效返回 `.unavailablePreferred`
    /// - 普通分享入口（`preferredId == nil`）：最近打开的可写用户会话 → 首个长期 Bot 主会话 → 首个可运行项目会话
    @MainActor
    public static func resolve(
        preferredId: String?,
        lastOpenedId: String?,
        in mirror: EngineMirror
    ) -> ShareTargetResolution {
        if let preferredId {
            guard let target = writableTarget(for: preferredId, in: mirror),
                  isShareSuggestionEligible(target) else {
                return .unavailablePreferred
            }
            return .target(target)
        }
        if let lastOpenedId, let target = writableTarget(for: lastOpenedId, in: mirror) {
            return .target(target)
        }
        if let fallback = mirror.railIds.compactMap({ writableTarget(for: $0, in: mirror) }).first {
            return .target(fallback)
        }
        if let runnable = mirror.runnableThreads.compactMap(mirror.target(for:)).first {
            return .target(runnable)
        }
        return .noAvailableTarget
    }

    /// 指定会话 ID 是否对应可接收分享内容的用户会话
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

/// 从分享面板顶部点选的 Bot 建议里解析目标会话：优先会话标识，其次第一个收件人
public enum ShareIntentTarget {
    public static func conversationId(conversationIdentifier: String?, recipientIdentifiers: [String]) -> String? {
        let candidates = [conversationIdentifier] + recipientIdentifiers.map(Optional.some)
        return candidates.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty })
    }
}
