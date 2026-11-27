import Foundation

/// 用户功能开关与唤起快捷键（features.json；缺失的字段取默认值）
public struct FeatureSettings: Codable, Equatable, Sendable {
    public var enableSelectionCapture: Bool
    public var enableClipboardFallback: Bool
    public var enableScreenshot: Bool
    public var enableAttachments: Bool
    /// 唤起对话浮窗的全局快捷键；为空时使用默认 ⌥Space
    public var quickEntryHotKey: HotKeyCombo?

    public init(
        enableSelectionCapture: Bool = true,
        enableClipboardFallback: Bool = true,
        enableScreenshot: Bool = true,
        enableAttachments: Bool = true,
        quickEntryHotKey: HotKeyCombo? = nil
    ) {
        self.enableSelectionCapture = enableSelectionCapture
        self.enableClipboardFallback = enableClipboardFallback
        self.enableScreenshot = enableScreenshot
        self.enableAttachments = enableAttachments
        self.quickEntryHotKey = quickEntryHotKey
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enableSelectionCapture = try c.decodeIfPresent(Bool.self, forKey: .enableSelectionCapture) ?? true
        enableClipboardFallback = try c.decodeIfPresent(Bool.self, forKey: .enableClipboardFallback) ?? true
        enableScreenshot = try c.decodeIfPresent(Bool.self, forKey: .enableScreenshot) ?? true
        enableAttachments = try c.decodeIfPresent(Bool.self, forKey: .enableAttachments) ?? true
        quickEntryHotKey = try c.decodeIfPresent(HotKeyCombo.self, forKey: .quickEntryHotKey)
    }
}

/// AgentBot 仅依赖的两项系统权限
public enum SystemPermission: String, CaseIterable, Sendable, Identifiable {
    case accessibility
    case screenRecording

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .accessibility: return "辅助功能"
        case .screenRecording: return "屏幕录制"
        }
    }

    public var purpose: String {
        switch self {
        case .accessibility: return "读取当前前台 App 选中的文字"
        case .screenRecording: return "框选屏幕截图交给 Agent"
        }
    }

    public var systemImage: String {
        switch self {
        case .accessibility: return "accessibility"
        case .screenRecording: return "rectangle.dashed.badge.record"
        }
    }

    public var tccServiceName: String {
        switch self {
        case .accessibility: return "Accessibility"
        case .screenRecording: return "ScreenCapture"
        }
    }

    public var settingsAnchor: String {
        switch self {
        case .accessibility: return "Privacy_Accessibility"
        case .screenRecording: return "Privacy_ScreenCapture"
        }
    }
}

/// 功能生效前提条件快照
public struct FeaturePrerequisites: Equatable, Sendable {
    public var hasAccessibilityPermission: Bool
    public var hasScreenRecordingPermission: Bool

    public init(
        hasAccessibilityPermission: Bool,
        hasScreenRecordingPermission: Bool
    ) {
        self.hasAccessibilityPermission = hasAccessibilityPermission
        self.hasScreenRecordingPermission = hasScreenRecordingPermission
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
    public let clipboardFallback: FeatureStatus
    public let screenshot: FeatureStatus
    public let attachments: FeatureStatus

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

        let axReason = "未授予「辅助功能」权限"
        let screenReason = "未授予「屏幕录制」权限"

        return EffectiveFeatures(
            selectionCapture: gate(settings.enableSelectionCapture, ready: prerequisites.hasAccessibilityPermission, reason: axReason, permission: .accessibility),
            clipboardFallback: gate(settings.enableSelectionCapture && settings.enableClipboardFallback, ready: prerequisites.hasAccessibilityPermission, reason: axReason, permission: .accessibility),
            screenshot: gate(settings.enableScreenshot, ready: prerequisites.hasScreenRecordingPermission, reason: screenReason, permission: .screenRecording),
            attachments: FeatureStatus(isAvailable: true, isActive: settings.enableAttachments)
        )
    }

    /// 用户已开启但被系统权限挡住的权限列表（去重且保序）
    public var missingPermissions: [SystemPermission] {
        let blocked = Set([selectionCapture, clipboardFallback, screenshot].compactMap(\.blockingPermission))
        return SystemPermission.allCases.filter(blocked.contains)
    }
}
