import LuluBotClient
import LuluBotCore
import LuluBotKit
import AppKit
import Foundation
import Observation
import UserNotifications


/// 负责 macOS 原生通知权限、焦点抑制（正在看该对话时不打扰）、同 Bot 合并与点击跳转
@MainActor
@Observable
final class AppNotificationService: NSObject, UNUserNotificationCenterDelegate {
    private(set) var authorizationStatus: UNAuthorizationStatus = .notDetermined

    /// 判断用户当前是否正在前台查看该会话窗口（为 true 时抑制横幅通知）
    @ObservationIgnored var isBotConversationFocused: ((ConversationRef) -> Bool)?
    /// 点击系统通知时打开并聚焦对应跨服会话
    @ObservationIgnored var onOpenBotFromNotification: ((ConversationRef) -> Void)?

    private var isBundledApp: Bool {
        Bundle.main.bundleURL.pathExtension == "app"
    }

    override init() {
        super.init()
        if isBundledApp {
            UNUserNotificationCenter.current().delegate = self
            Task { await refreshAuthorizationStatus() }
            NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    await self?.refreshAuthorizationStatus()
                }
            }
        }
    }

    func refreshAuthorizationStatus() async {
        guard isBundledApp else { return }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        authorizationStatus = settings.authorizationStatus
    }

    @discardableResult
    func requestAuthorization() async -> Bool {
        guard isBundledApp else { return false }
        let center = UNUserNotificationCenter.current()
        do {
            let granted = try await center.requestAuthorization(options: [.alert, .sound, .badge])
            await refreshAuthorizationStatus()
            return granted
        } catch {
            await refreshAuthorizationStatus()
            return false
        }
    }

    func openSystemNotificationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    /// 清除指定跨服会话在通知中心已投递的通知（打开或切回该会话时调用）
    func clearNotifications(for ref: ConversationRef) {
        guard isBundledApp else { return }
        let prefix = "lulubot.\(ref.compositeKey)."
        Task {
            let center = UNUserNotificationCenter.current()
            let delivered = await center.deliveredNotifications()
            let ids = delivered
                .map(\.request.identifier)
                .filter { $0.hasPrefix(prefix) }
            if !ids.isEmpty {
                center.removeDeliveredNotifications(withIdentifiers: ids)
            }
        }
    }

    /// 按当前窗口焦点决定是否发送系统通知（默认全部事件开启，仅前台聚焦对应对话时抑制）
    /// conversationId：消息所在会话（群聊为群 id），通知按会话归组、点开直达该会话；为空时即该 Bot 的单聊
    func notify(_ kind: BotNotificationKind, bot: Bot, serverId: String, conversationId: String? = nil) {
        guard isBundledApp else { return }
        let ref = ConversationRef(serverId: serverId, conversationId: conversationId ?? bot.id)
        if isBotConversationFocused?(ref) == true { return }

        let payload = Self.buildPayload(kind: kind, bot: bot, key: ref.compositeKey, playSound: true, serverId: serverId)
        Task { [weak self] in
            await self?.deliver(payload)
        }
    }

    private func deliver(_ payload: NotificationPayload) async {
        let center = UNUserNotificationCenter.current()
        let current = await center.notificationSettings().authorizationStatus
        authorizationStatus = current

        switch current {
        case .notDetermined:
            let granted = await requestAuthorization()
            guard granted else { return }
        case .authorized, .provisional, .ephemeral:
            break
        case .denied:
            return
        @unknown default:
            return
        }

        let content = UNMutableNotificationContent()
        content.title = payload.title
        if let subtitle = payload.subtitle, !subtitle.isEmpty {
            content.subtitle = subtitle
        }
        content.body = payload.body
        content.threadIdentifier = payload.threadIdentifier
        if payload.playSound {
            content.sound = .default
        }
        content.userInfo = ["botId": payload.botId, "serverId": payload.serverId]

        let request = UNNotificationRequest(
            identifier: payload.identifier,
            content: content,
            trigger: nil
        )
        try? await center.add(request)
    }

    // MARK: - 内容构建

    private struct NotificationPayload: Sendable {
        let identifier: String
        let threadIdentifier: String
        let botId: String
        let title: String
        let subtitle: String?
        let body: String
        let playSound: Bool
        let serverId: String
    }

    private static func buildPayload(
        kind: BotNotificationKind,
        bot: Bot,
        key: String,
        playSound: Bool,
        serverId: String
    ) -> NotificationPayload {
        let thread = "bot-\(key)"
        switch kind {
        case .reply(let summary):
            let preview = plainPreview(from: summary, limit: 140)
            return NotificationPayload(
                identifier: "lulubot.\(key).reply",
                threadIdentifier: thread,
                botId: key,
                title: bot.name,
                subtitle: nil,
                body: preview.isEmpty ? L("已完成回复", "Reply completed") : preview,
                playSound: playSound,
                serverId: serverId
            )

        case .proactivePost(let label, let summary):
            let preview = plainPreview(from: summary, limit: 140)
            return NotificationPayload(
                identifier: "lulubot.\(key).reply",
                threadIdentifier: thread,
                botId: key,
                title: bot.name,
                subtitle: DispatchTask.localizedProactiveLabel(label),
                body: preview.isEmpty ? L("收到一条新消息", "New message") : preview,
                playSound: playSound,
                serverId: serverId
            )

        case .taskFailed(let reason):
            let preview = plainPreview(from: reason, limit: 140)
            return NotificationPayload(
                identifier: "lulubot.\(key).reply",
                threadIdentifier: thread,
                botId: key,
                title: bot.name,
                subtitle: L("任务执行失败", "Task Failed"),
                body: preview.isEmpty ? L("请打开对话查看详情并重试", "Open chat for details and retry") : preview,
                playSound: playSound,
                serverId: serverId
            )

        case .question(let title):
            let preview = plainPreview(from: title, limit: 140)
            return NotificationPayload(
                identifier: "lulubot.\(key).interaction",
                threadIdentifier: thread,
                botId: key,
                title: bot.name,
                subtitle: L("需要你回答", "Needs Your Answer"),
                body: preview.isEmpty ? L("有一个待作答的问题", "Waiting for your answer") : preview,
                playSound: playSound,
                serverId: serverId
            )

        case .blocked(let prompt):
            let subtitle: String
            switch prompt?.kind {
            case .permission: subtitle = L("等待批准操作", "Permission Required")
            case .auth: subtitle = L("需要登录或授权", "Sign-in Required")
            case .question: subtitle = L("等待你回应", "Waiting for Reply")
            case .unknown, nil: subtitle = L("等待你处理", "Needs Attention")
            }
            let body = plainPreview(from: prompt?.message ?? "", limit: 140)
            return NotificationPayload(
                identifier: "lulubot.\(key).interaction",
                threadIdentifier: thread,
                botId: key,
                title: bot.name,
                subtitle: subtitle,
                body: body.isEmpty ? L("请打开对话或终端确认后继续", "Open chat or Terminal to continue") : body,
                playSound: playSound,
                serverId: serverId
            )

        case .subagentBlocked(let subagentName, let message):
            let body = plainPreview(from: message ?? "", limit: 140)
            return NotificationPayload(
                identifier: "lulubot.\(key).subagent.\(subagentName)",
                threadIdentifier: thread,
                botId: key,
                title: bot.name,
                subtitle: L("子代理「\(subagentName)」等待处理", "Subagent \"\(subagentName)\" needs attention"),
                body: body.isEmpty ? L("请打开对话或终端查看子代理状态", "Open chat or Terminal to inspect subagent") : body,
                playSound: playSound,
                serverId: serverId
            )

        case .scheduleFailed(let scheduleId, let scheduleName, let reason):
            let body = plainPreview(from: reason, limit: 140)
            return NotificationPayload(
                identifier: "lulubot.\(key).schedule.\(scheduleId)",
                threadIdentifier: thread,
                botId: key,
                title: bot.name,
                subtitle: L("定时任务「\(scheduleName)」触发失败", "Schedule \"\(scheduleName)\" Failed"),
                body: body.isEmpty ? L("请打开详情查看定时任务状态", "Open details to inspect schedule status") : body,
                playSound: playSound,
                serverId: serverId
            )

        case .scheduleSessionBlocked(let prompt):
            let subtitle: String
            switch prompt?.kind {
            case .permission: subtitle = L("后台定时会话等待批准操作", "Schedule Session Needs Permission")
            case .auth: subtitle = L("后台定时会话需要登录或授权", "Schedule Session Sign-in Required")
            case .question: subtitle = L("后台定时会话等待你回应", "Schedule Session Needs Reply")
            case .unknown, nil: subtitle = L("后台定时会话等待处理", "Schedule Session Needs Attention")
            }
            let body = plainPreview(from: prompt?.message ?? "", limit: 140)
            return NotificationPayload(
                identifier: "lulubot.\(key).schedule.session",
                threadIdentifier: thread,
                botId: key,
                title: bot.name,
                subtitle: subtitle,
                body: body.isEmpty ? L("请打开后台定时会话终端确认后继续", "Open the schedule session terminal to continue") : body,
                playSound: playSound,
                serverId: serverId
            )

        case .scheduleSessionError(let message):
            let body = plainPreview(from: message, limit: 140)
            return NotificationPayload(
                identifier: "lulubot.\(key).schedule.session",
                threadIdentifier: thread,
                botId: key,
                title: bot.name,
                subtitle: L("后台定时会话异常", "Schedule Session Error"),
                body: body.isEmpty ? L("请打开后台定时会话终端排查原因", "Open the schedule session terminal to inspect") : body,
                playSound: playSound,
                serverId: serverId
            )
        }
    }

    /// 剥离常见 Markdown 标记并折叠空白，生成干净的通知摘要
    static func plainPreview(from markdown: String, limit: Int) -> String {
        var text = markdown
        // 移除代码块围栏行
        text = text.replacingOccurrences(of: #"```[^\n]*"#, with: " ", options: .regularExpression)
        // [label](url) -> label
        text = text.replacingOccurrences(of: #"\[([^\]]+)\]\([^\)]+\)"#, with: "$1", options: .regularExpression)
        // 行首标题 / 引用 / 列表符
        text = text.replacingOccurrences(of: #"(?m)^\s*(#{1,6}\s+|>\s+|[-*+]\s+|\d+\.\s+)"#, with: "", options: .regularExpression)
        // 粗体 / 斜体 / 行内代码
        text = text.replacingOccurrences(of: #"[`*_~]+"#, with: "", options: .regularExpression)
        // 折叠连续换行与空白
        let collapsed = text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard collapsed.count > limit else { return collapsed }
        return String(collapsed.prefix(limit)) + "…"
    }

    // MARK: - UNUserNotificationCenterDelegate

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let userInfo = response.notification.request.content.userInfo
        let botId = userInfo["botId"] as? String
        let serverId = userInfo["serverId"] as? String ?? MenuBarIPC.localServerId
        await MainActor.run {
            if let botId {
                self.onOpenBotFromNotification?(ConversationRef(serverId: serverId, conversationId: botId))
            }
        }
    }
}
