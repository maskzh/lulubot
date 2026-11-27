import Foundation

/// 用户可手动控制的功能开关配置（参考 Raycast，持久化于 ~/.botdock/features.json）
public struct FeatureSettings: Codable, Equatable, Sendable {
    public var enableSelectionCapture: Bool
    public var enableClipboardFallback: Bool
    public var enableBrowserURL: Bool
    public var enableFinderFiles: Bool
    public var enableAXTree: Bool
    public var enableScreenshot: Bool
    public var enableAttachments: Bool
    public var enableDeepSeekOCR: Bool
    public var enableVoiceInput: Bool
    public var enableLocalVisionOCR: Bool

    public init(
        enableSelectionCapture: Bool = true,
        enableClipboardFallback: Bool = true,
        enableBrowserURL: Bool = true,
        enableFinderFiles: Bool = true,
        enableAXTree: Bool = true,
        enableScreenshot: Bool = true,
        enableAttachments: Bool = true,
        enableDeepSeekOCR: Bool = true,
        enableVoiceInput: Bool = true,
        enableLocalVisionOCR: Bool = true
    ) {
        self.enableSelectionCapture = enableSelectionCapture
        self.enableClipboardFallback = enableClipboardFallback
        self.enableBrowserURL = enableBrowserURL
        self.enableFinderFiles = enableFinderFiles
        self.enableAXTree = enableAXTree
        self.enableScreenshot = enableScreenshot
        self.enableAttachments = enableAttachments
        self.enableDeepSeekOCR = enableDeepSeekOCR
        self.enableVoiceInput = enableVoiceInput
        self.enableLocalVisionOCR = enableLocalVisionOCR
    }
}

/// BotDock 用到的 macOS 系统权限
public enum SystemPermission: String, CaseIterable, Sendable, Identifiable {
    case accessibility
    case screenRecording
    case automation
    case microphone

    public var id: String { rawValue }
}

/// 各项功能生效所需的前提条件快照（配置项 / 系统权限）
public struct FeaturePrerequisites: Equatable, Sendable {
    public var hasDeepSeekAPIKey: Bool
    public var hasAccessibilityPermission: Bool
    public var hasScreenRecordingPermission: Bool

    public init(
        hasDeepSeekAPIKey: Bool,
        hasAccessibilityPermission: Bool,
        hasScreenRecordingPermission: Bool
    ) {
        self.hasDeepSeekAPIKey = hasDeepSeekAPIKey
        self.hasAccessibilityPermission = hasAccessibilityPermission
        self.hasScreenRecordingPermission = hasScreenRecordingPermission
    }
}

/// 单项功能的最终门控状态
public struct FeatureStatus: Equatable, Sendable {
    public let isAvailable: Bool
    public let isActive: Bool
    public let unavailableReason: String?
    /// 用户已开启、但被该系统权限挡住（缺 API Key 等非权限原因时为 nil）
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

/// 结合「用户开关 + 前提条件」计算出的最终生效能力集合：前提未提供时一律关闭
public struct EffectiveFeatures: Equatable, Sendable {
    public let selectionCapture: FeatureStatus
    public let clipboardFallback: FeatureStatus
    public let browserURL: FeatureStatus
    public let finderFiles: FeatureStatus
    public let axTree: FeatureStatus
    public let screenshot: FeatureStatus
    public let attachments: FeatureStatus
    public let deepSeekOCR: FeatureStatus
    public let voiceInput: FeatureStatus
    public let localVisionOCR: FeatureStatus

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
            return FeatureStatus(isAvailable: true, isActive: toggle, unavailableReason: nil)
        }

        let axReason = "未授予「辅助功能」权限"
        let screenReason = "未授予「屏幕录制」权限"
        let deepSeekReason = "未配置 DeepSeek API Key"

        return EffectiveFeatures(
            selectionCapture: gate(settings.enableSelectionCapture, ready: prerequisites.hasAccessibilityPermission, reason: axReason, permission: .accessibility),
            clipboardFallback: gate(settings.enableSelectionCapture && settings.enableClipboardFallback, ready: prerequisites.hasAccessibilityPermission, reason: axReason, permission: .accessibility),
            browserURL: FeatureStatus(isAvailable: true, isActive: settings.enableBrowserURL),
            finderFiles: FeatureStatus(isAvailable: true, isActive: settings.enableFinderFiles),
            axTree: gate(settings.enableAXTree, ready: prerequisites.hasAccessibilityPermission, reason: axReason, permission: .accessibility),
            screenshot: gate(settings.enableScreenshot, ready: prerequisites.hasScreenRecordingPermission, reason: screenReason, permission: .screenRecording),
            attachments: FeatureStatus(isAvailable: true, isActive: settings.enableAttachments),
            deepSeekOCR: gate(settings.enableDeepSeekOCR, ready: prerequisites.hasDeepSeekAPIKey, reason: deepSeekReason),
            voiceInput: gate(settings.enableVoiceInput, ready: prerequisites.hasDeepSeekAPIKey, reason: deepSeekReason),
            localVisionOCR: FeatureStatus(isAvailable: true, isActive: settings.enableLocalVisionOCR)
        )
    }

    /// 已开启但被系统权限挡住的权限列表（去重，按 SystemPermission 声明顺序）
    public var missingPermissions: [SystemPermission] {
        let blocked = Set([selectionCapture, clipboardFallback, browserURL, finderFiles, axTree, screenshot,
                           attachments, deepSeekOCR, voiceInput, localVisionOCR].compactMap(\.blockingPermission))
        return SystemPermission.allCases.filter(blocked.contains)
    }
}
