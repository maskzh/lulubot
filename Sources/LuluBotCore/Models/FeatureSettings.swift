import Foundation

/// 对话内容区字号档位（仅作用于消息正文、Markdown 标题/代码块/表格，不缩放窗口控件与侧栏）
public enum ChatFontSize: String, Codable, CaseIterable, Identifiable, Sendable {
    case small
    case medium
    case large
    case extraLarge

    /// 各档正文基准字号（pt）
    private static let smallBodyPt: CGFloat = 13
    private static let mediumBodyPt: CGFloat = 14
    private static let largeBodyPt: CGFloat = 15
    private static let extraLargeBodyPt: CGFloat = 16
    /// 代码块 / 行内代码相对正文的字号差值（pt）
    private static let codeSizeOffset: CGFloat = -1
    /// Markdown 标题相对正文的字号增量（pt）
    private static let h1Offset: CGFloat = 5
    private static let h2Offset: CGFloat = 3
    private static let h3Offset: CGFloat = 1

    public var id: String { rawValue }

    /// 移动端的对话字号档位：取与 Mac 默认相同的档位（字号设置只在 Mac 上提供，iOS 随系统字号缩放）
    public static let mobile: ChatFontSize = .medium

    #if os(iOS)
    /// 平台尺寸倍率：iOS 字阶整体下调一档后（正文 16pt）是 Mac（正文 13pt）的 16/13，iOS 上字号与尺寸同比放大（DS 令牌统一按此值换算）
    public static let platformScale: CGFloat = 16.0 / 13.0
    #else
    public static let platformScale: CGFloat = 1
    #endif

    /// 系统字号设置带来的对话字号缩放（iOS 随「更大字体」设置在主线程更新，Mac 恒为 1）
    nonisolated(unsafe) public static var textScale: CGFloat = 1

    /// Mac 上的正文字号（各档基准）
    private var macBodyPointSize: CGFloat {
        switch self {
        case .small: Self.smallBodyPt
        case .medium: Self.mediumBodyPt
        case .large: Self.largeBodyPt
        case .extraLarge: Self.extraLargeBodyPt
        }
    }

    private static func scaled(_ macPointSize: CGFloat) -> CGFloat {
        (macPointSize * platformScale * textScale).rounded()
    }

    public var bodyPointSize: CGFloat {
        Self.scaled(macBodyPointSize)
    }

    public var codePointSize: CGFloat {
        Self.scaled(macBodyPointSize + Self.codeSizeOffset)
    }

    public func headingPointSize(level: Int) -> CGFloat {
        switch level {
        case 1: return Self.scaled(macBodyPointSize + Self.h1Offset)
        case 2: return Self.scaled(macBodyPointSize + Self.h2Offset)
        case 3: return Self.scaled(macBodyPointSize + Self.h3Offset)
        default: return bodyPointSize
        }
    }

    /// 放大一档（已最大时保持不变）
    public var increased: ChatFontSize {
        let all = Self.allCases
        guard let idx = all.firstIndex(of: self), idx + 1 < all.count else { return self }
        return all[idx + 1]
    }

    /// 缩小一档（已最小时保持不变）
    public var decreased: ChatFontSize {
        let all = Self.allCases
        guard let idx = all.firstIndex(of: self), idx > 0 else { return self }
        return all[idx - 1]
    }

    public var displayName: String {
        switch self {
        case .small: return L("小 (13pt)", "Small (13pt)")
        case .medium: return L("标准 (14pt)", "Default (14pt)")
        case .large: return L("大 (15pt)", "Large (15pt)")
        case .extraLarge: return L("特大 (16pt)", "Extra Large (16pt)")
        }
    }
}

/// 点开应用通知时打开的窗口
public enum NotificationOpenTarget: String, Codable, CaseIterable, Identifiable, Sendable {
    /// 主窗口（该对话的独立窗口已打开时聚焦独立窗口）
    case mainWindow
    /// 该 Bot / 群聊的独立窗口
    case standaloneWindow

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .mainWindow: return L("主窗口", "Main Window")
        case .standaloneWindow: return L("独立窗口", "Standalone Window")
        }
    }
}

/// 用户功能开关与唤起快捷键（features.json；缺失的字段取默认值）
public struct FeatureSettings: Codable, Equatable, Sendable {
    public var enableSelectionCapture: Bool
    /// 划选文字后在鼠标旁浮现 Bot 快捷发送浮条（Mac 专属，依赖辅助功能权限）
    public var enableSelectionPopup: Bool
    public var enableClipboardFallback: Bool
    public var enableScreenshot: Bool
    public var enableAttachments: Bool
    /// Apple 提醒事项（EventKit）
    public var enableReminders: Bool
    /// Apple 日历（EventKit）
    public var enableCalendar: Bool
    /// Apple 备忘录（Notes）
    public var enableNotes: Bool
    /// Apple 快捷指令（Shortcuts）
    public var enableShortcuts: Bool
    /// macOS 剪贴板读写与打开应用/文件
    public var enableSystemControl: Bool
    /// 唤起对话浮窗的全局快捷键；为空且未禁用时使用默认 ⌥Space
    public var quickEntryHotKey: HotKeyCombo?
    /// 为 true 时显式取消主窗口全局快捷键（允许用户清空不绑定）
    public var disableQuickEntryHotKey: Bool
    /// 应用界面语言（跟随系统 / 简体中文 / English）
    public var language: AppLanguage
    /// 对话正文字号（主窗口与 Bot 独立窗口同步生效）
    public var chatFontSize: ChatFontSize
    /// 点开应用通知时打开的窗口
    public var notificationOpensIn: NotificationOpenTarget
    /// 远程访问：打开后 server 托管独立 Tailscale 节点，手机经 tailnet 连接（访问控制交给 tailnet ACL）
    public var enableRemoteAccess: Bool
    /// Bark iOS 推送开关（默认关闭）
    public var barkPushEnabled: Bool
    /// Bark 推送地址（如 https://bark-worker.maskzh.workers.dev/<key>）
    public var barkPushURL: String
    /// Bark AES-CBC 加密密钥（留空表示明文发送，非空须为 16 / 24 / 32 字节）
    public var barkPushEncryptionKey: String

    public init(
        enableSelectionCapture: Bool = true,
        enableSelectionPopup: Bool = true,
        enableClipboardFallback: Bool = true,
        enableScreenshot: Bool = true,
        enableAttachments: Bool = true,
        enableReminders: Bool = true,
        enableCalendar: Bool = true,
        enableNotes: Bool = true,
        enableShortcuts: Bool = true,
        enableSystemControl: Bool = true,
        quickEntryHotKey: HotKeyCombo? = nil,
        disableQuickEntryHotKey: Bool = false,
        language: AppLanguage = .system,
        chatFontSize: ChatFontSize = .medium,
        notificationOpensIn: NotificationOpenTarget = .mainWindow,
        enableRemoteAccess: Bool = false,
        barkPushEnabled: Bool = false,
        barkPushURL: String = "",
        barkPushEncryptionKey: String = ""
    ) {
        self.enableSelectionCapture = enableSelectionCapture
        self.enableSelectionPopup = enableSelectionPopup
        self.enableClipboardFallback = enableClipboardFallback
        self.enableScreenshot = enableScreenshot
        self.enableAttachments = enableAttachments
        self.enableReminders = enableReminders
        self.enableCalendar = enableCalendar
        self.enableNotes = enableNotes
        self.enableShortcuts = enableShortcuts
        self.enableSystemControl = enableSystemControl
        self.quickEntryHotKey = quickEntryHotKey
        self.disableQuickEntryHotKey = disableQuickEntryHotKey
        self.language = language
        self.chatFontSize = chatFontSize
        self.notificationOpensIn = notificationOpensIn
        self.enableRemoteAccess = enableRemoteAccess
        self.barkPushEnabled = barkPushEnabled
        self.barkPushURL = barkPushURL
        self.barkPushEncryptionKey = barkPushEncryptionKey
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enableSelectionCapture = try c.decodeIfPresent(Bool.self, forKey: .enableSelectionCapture) ?? true
        enableSelectionPopup = try c.decodeIfPresent(Bool.self, forKey: .enableSelectionPopup) ?? true
        enableClipboardFallback = try c.decodeIfPresent(Bool.self, forKey: .enableClipboardFallback) ?? true
        enableScreenshot = try c.decodeIfPresent(Bool.self, forKey: .enableScreenshot) ?? true
        enableAttachments = try c.decodeIfPresent(Bool.self, forKey: .enableAttachments) ?? true
        enableReminders = try c.decodeIfPresent(Bool.self, forKey: .enableReminders) ?? true
        enableCalendar = try c.decodeIfPresent(Bool.self, forKey: .enableCalendar) ?? true
        enableNotes = try c.decodeIfPresent(Bool.self, forKey: .enableNotes) ?? true
        enableShortcuts = try c.decodeIfPresent(Bool.self, forKey: .enableShortcuts) ?? true
        enableSystemControl = try c.decodeIfPresent(Bool.self, forKey: .enableSystemControl) ?? true
        quickEntryHotKey = try c.decodeIfPresent(HotKeyCombo.self, forKey: .quickEntryHotKey)
        disableQuickEntryHotKey = try c.decodeIfPresent(Bool.self, forKey: .disableQuickEntryHotKey) ?? false
        language = try c.decodeIfPresent(AppLanguage.self, forKey: .language) ?? .system
        chatFontSize = try c.decodeIfPresent(ChatFontSize.self, forKey: .chatFontSize) ?? .medium
        notificationOpensIn = try c.decodeIfPresent(NotificationOpenTarget.self, forKey: .notificationOpensIn) ?? .mainWindow
        enableRemoteAccess = try c.decodeIfPresent(Bool.self, forKey: .enableRemoteAccess) ?? false
        barkPushEnabled = try c.decodeIfPresent(Bool.self, forKey: .barkPushEnabled) ?? false
        barkPushURL = try c.decodeIfPresent(String.self, forKey: .barkPushURL) ?? ""
        barkPushEncryptionKey = try c.decodeIfPresent(String.self, forKey: .barkPushEncryptionKey) ?? ""
    }
}

/// LuluBot 依赖的 macOS 系统权限
public enum SystemPermission: String, CaseIterable, Sendable, Identifiable {
    case accessibility
    case screenRecording
    case reminders
    case calendars

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .accessibility: return L("辅助功能", "Accessibility")
        case .screenRecording: return L("屏幕录制", "Screen Recording")
        case .reminders: return L("提醒事项", "Reminders")
        case .calendars: return L("日历", "Calendar")
        }
    }

    public var purpose: String {
        switch self {
        case .accessibility: return L("读取当前前台 App 选中的文字", "Read selected text from the frontmost app")
        case .screenRecording: return L("框选屏幕截图交给 Agent", "Capture screen regions for your Bots")
        case .reminders: return L("查看、新建与完成 Apple 提醒事项", "View, create, and complete Apple Reminders")
        case .calendars: return L("查询与创建 Apple 日历日程", "Query and create Apple Calendar events")
        }
    }

    public var systemImage: String {
        switch self {
        case .accessibility: return "accessibility"
        case .screenRecording: return "viewfinder"
        case .reminders: return "checklist"
        case .calendars: return "calendar"
        }
    }

    public var tccServiceName: String {
        switch self {
        case .accessibility: return "Accessibility"
        case .screenRecording: return "ScreenCapture"
        case .reminders: return "Reminders"
        case .calendars: return "Calendar"
        }
    }

    public var settingsAnchor: String {
        switch self {
        case .accessibility: return "Privacy_Accessibility"
        case .screenRecording: return "Privacy_ScreenCapture"
        case .reminders: return "Privacy_Reminders"
        case .calendars: return "Privacy_Calendars"
        }
    }
}

/// 功能生效前提条件快照
public struct FeaturePrerequisites: Equatable, Sendable {
    public var hasAccessibilityPermission: Bool
    public var hasScreenRecordingPermission: Bool
    public var hasRemindersPermission: Bool
    public var hasCalendarsPermission: Bool

    public init(
        hasAccessibilityPermission: Bool,
        hasScreenRecordingPermission: Bool,
        hasRemindersPermission: Bool = true,
        hasCalendarsPermission: Bool = true
    ) {
        self.hasAccessibilityPermission = hasAccessibilityPermission
        self.hasScreenRecordingPermission = hasScreenRecordingPermission
        self.hasRemindersPermission = hasRemindersPermission
        self.hasCalendarsPermission = hasCalendarsPermission
    }
}

/// 单项功能的门控计算结果
public struct FeatureStatus: Equatable, Sendable {
    public let isAvailable: Bool
    public let isActive: Bool
    public let unavailableReason: String?
    public let blockingPermission: SystemPermission?

    public init(
        isAvailable: Bool,
        isActive: Bool,
        unavailableReason: String? = nil,
        blockingPermission: SystemPermission? = nil
    ) {
        self.isAvailable = isAvailable
        self.isActive = isActive
        self.unavailableReason = unavailableReason
        self.blockingPermission = blockingPermission
    }
}

/// 结合「用户开关 + 系统前提」得出的最终生效能力集合
public struct EffectiveFeatures: Equatable, Sendable {
    public let selectionCapture: FeatureStatus
    public let selectionPopup: FeatureStatus
    public let clipboardFallback: FeatureStatus
    public let screenshot: FeatureStatus
    public let attachments: FeatureStatus
    public let reminders: FeatureStatus
    public let calendar: FeatureStatus
    public let notes: FeatureStatus
    public let shortcuts: FeatureStatus
    public let systemControl: FeatureStatus

    public static func evaluate(
        settings: FeatureSettings,
        prerequisites: FeaturePrerequisites
    ) -> EffectiveFeatures {
        func gate(_ toggle: Bool, ready: Bool, reason: String, permission: SystemPermission? = nil) -> FeatureStatus {
            guard ready else {
                return FeatureStatus(
                    isAvailable: false,
                    isActive: false,
                    unavailableReason: reason,
                    blockingPermission: toggle ? permission : nil
                )
            }
            return FeatureStatus(isAvailable: true, isActive: toggle)
        }

        let axReason = L("未授予「辅助功能」权限", "Accessibility permission not granted")
        let screenReason = L("未授予「屏幕录制」权限", "Screen Recording permission not granted")
        let remindersReason = L("未授予「提醒事项」权限（首次使用时可按需授权）", "Reminders permission not granted (requested on first use)")
        let calendarReason = L("未授予「日历」权限（首次使用时可按需授权）", "Calendar permission not granted (requested on first use)")

        return EffectiveFeatures(
            selectionCapture: gate(settings.enableSelectionCapture, ready: prerequisites.hasAccessibilityPermission, reason: axReason, permission: .accessibility),
            selectionPopup: gate(settings.enableSelectionPopup, ready: prerequisites.hasAccessibilityPermission, reason: axReason, permission: .accessibility),
            clipboardFallback: gate(settings.enableSelectionCapture && settings.enableClipboardFallback, ready: prerequisites.hasAccessibilityPermission, reason: axReason, permission: .accessibility),
            screenshot: gate(settings.enableScreenshot, ready: prerequisites.hasScreenRecordingPermission, reason: screenReason, permission: .screenRecording),
            attachments: FeatureStatus(isAvailable: true, isActive: settings.enableAttachments),
            reminders: gate(settings.enableReminders, ready: prerequisites.hasRemindersPermission, reason: remindersReason, permission: .reminders),
            calendar: gate(settings.enableCalendar, ready: prerequisites.hasCalendarsPermission, reason: calendarReason, permission: .calendars),
            notes: FeatureStatus(isAvailable: true, isActive: settings.enableNotes),
            shortcuts: FeatureStatus(isAvailable: true, isActive: settings.enableShortcuts),
            systemControl: FeatureStatus(isAvailable: true, isActive: settings.enableSystemControl)
        )
    }

    /// 聊天顶栏强提醒缺失的核心系统权限（日历/提醒事项采用按需授权，不在顶栏常驻橙色告警）
    public var missingPermissions: [SystemPermission] {
        let blocked = Set([selectionCapture, clipboardFallback, screenshot].compactMap(\.blockingPermission))
        return SystemPermission.allCases.filter(blocked.contains)
    }
}
