import Foundation
import os

/// 应用界面语言选项（默认跟随 macOS 系统语言，支持首期简体中文与英语即时切换）
public enum AppLanguage: String, Codable, CaseIterable, Sendable, Identifiable {
    case system
    case zhHans = "zh-Hans"
    case english = "en"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .system: return L("跟随系统", "System Default")
        case .zhHans: return "简体中文"
        case .english: return "English"
        }
    }
}

/// 解析后的实际生效语言
public enum ResolvedLanguage: String, Equatable, Sendable {
    case zhHans = "zh-Hans"
    case en = "en"
}

/// 全局轻量本地化中心（线程安全，供 LuluBotCore 与 LuluBotApp 共用）
public enum L10n {
    private static let lock = OSAllocatedUnfairLock<AppLanguage>(initialState: .system)

    public static var preferredLanguage: AppLanguage {
        get { lock.withLock { $0 } }
        set { lock.withLock { $0 = newValue } }
    }

    /// 当前生效语言：若选择「跟随系统」，按系统首选语言判断（中文 → 简体中文，其余 → 英语）
    public static var resolved: ResolvedLanguage {
        resolve(preferredLanguage, systemLanguages: Locale.preferredLanguages)
    }

    public static func resolve(_ language: AppLanguage, systemLanguages: [String]) -> ResolvedLanguage {
        switch language {
        case .zhHans:
            return .zhHans
        case .english:
            return .en
        case .system:
            if let first = systemLanguages.first?.lowercased(), first.hasPrefix("zh") {
                return .zhHans
            }
            return .en
        }
    }

    /// 当前语言对应的应用显示名称（简体中文：鹿鹿；English：LuluBot）
    public static var appName: String {
        L("鹿鹿", "LuluBot")
    }

    /// 当前生效语言对应的 Locale（供日期、时间格式化使用）
    public static var locale: Locale {
        Locale(identifier: resolved == .en ? "en_US" : "zh_Hans_CN")
    }
}

/// 双语本地化辅助函数：首期支持简体中文与英语，调用点零键名漂移
@inline(__always)
public func L(_ zh: String, _ en: String) -> String {
    L10n.resolved == .en ? en : zh
}
