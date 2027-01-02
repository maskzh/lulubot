import Foundation
import LuluBotClient
import LuluBotCore

// 平台无关的声明式菜单模型（Mac 与 iOS 共用）：一份菜单定义交给各端原生渲染器
// （iOS `UIMenu`、Mac `NSMenu`），不在 SwiftUI 里使用系统自带的菜单视图与右键修饰符。

/// 菜单图标：SF Symbol 名、资源图片名（Agent 品牌图标用资源图片并保留原色）或 Bot 圆形头像（Lead 带右下角金星徽标）
public enum MenuIcon: Equatable, Sendable {
    case systemImage(String)
    case assetImage(String)
    case botAvatar(Bot, isLead: Bool = false)
}

/// 菜单快捷键修饰键（只有 Mac 渲染器展示并响应，iOS 忽略）
public struct MenuKeyModifiers: OptionSet, Sendable {
    public let rawValue: Int

    public init(rawValue: Int) {
        self.rawValue = rawValue
    }

    /// ⌘
    public static let command = MenuKeyModifiers(rawValue: 1 << 0)
    /// ⌥
    public static let option = MenuKeyModifiers(rawValue: 1 << 1)
    /// ⌃
    public static let control = MenuKeyModifiers(rawValue: 1 << 2)
    /// ⇧
    public static let shift = MenuKeyModifiers(rawValue: 1 << 3)
}

/// 菜单项：标题、图标、勾选态、禁用态、破坏性样式、可选快捷键与动作
public struct MenuAction {
    /// 菜单项语义：破坏性项在 Mac 与 iOS 上都用系统红色样式
    public enum Role: Equatable, Sendable {
        case normal
        case destructive
    }

    public let title: String
    /// 菜单项副标题（标题下方的小字说明；Mac 与 iOS 都用系统菜单的 subtitle 样式）
    public let subtitle: String?
    public let icon: MenuIcon?
    public let isChecked: Bool
    public let isEnabled: Bool
    public let role: Role
    /// 菜单右缘展示的快捷键（如 "o" + ⌘⌥）；nil 表示不展示
    public let keyEquivalent: String?
    public let keyEquivalentModifiers: MenuKeyModifiers
    public let handler: @MainActor () -> Void

    public init(
        title: String,
        subtitle: String? = nil,
        icon: MenuIcon? = nil,
        isChecked: Bool = false,
        isEnabled: Bool = true,
        role: Role = .normal,
        keyEquivalent: String? = nil,
        keyEquivalentModifiers: MenuKeyModifiers = [],
        handler: @escaping @MainActor () -> Void
    ) {
        self.title = title
        self.subtitle = subtitle
        self.icon = icon
        self.isChecked = isChecked
        self.isEnabled = isEnabled
        self.role = role
        self.keyEquivalent = keyEquivalent
        self.keyEquivalentModifiers = keyEquivalentModifiers
        self.handler = handler
    }
}

/// 菜单元素：菜单项、子菜单、分隔线、分组
public struct MenuElement {
    public enum Content {
        case action(MenuAction)
        /// 子菜单；subtitle 在标题下方展示当前选中值（iOS 与 Mac 都用系统 subtitle 样式）
        case submenu(title: String, icon: MenuIcon?, elements: [MenuElement], subtitle: String? = nil)
        case separator
        /// 分组：渲染器在组与组之间画分隔；标题只在支持分组标题的端显示
        case group(title: String?, elements: [MenuElement])
    }

    public let content: Content

    public init(_ content: Content) {
        self.content = content
    }

    /// 普通菜单项
    public static func action(
        title: String,
        subtitle: String? = nil,
        icon: MenuIcon? = nil,
        isChecked: Bool = false,
        isEnabled: Bool = true,
        role: MenuAction.Role = .normal,
        keyEquivalent: String? = nil,
        keyEquivalentModifiers: MenuKeyModifiers = [],
        handler: @escaping @MainActor () -> Void
    ) -> MenuElement {
        MenuElement(.action(MenuAction(
            title: title,
            subtitle: subtitle,
            icon: icon,
            isChecked: isChecked,
            isEnabled: isEnabled,
            role: role,
            keyEquivalent: keyEquivalent,
            keyEquivalentModifiers: keyEquivalentModifiers,
            handler: handler
        )))
    }

    /// 子菜单
    public static func submenu(
        title: String,
        subtitle: String? = nil,
        icon: MenuIcon? = nil,
        elements: [MenuElement]
    ) -> MenuElement {
        MenuElement(.submenu(title: title, icon: icon, elements: elements, subtitle: subtitle))
    }

    /// 分隔线
    public static var separator: MenuElement {
        MenuElement(.separator)
    }

    /// 分组（组标题只在 Mac 菜单上作为分组标题显示）
    public static func group(title: String? = nil, _ elements: [MenuElement]) -> MenuElement {
        MenuElement(.group(title: title, elements: elements))
    }
}

/// 一份完整菜单定义：可选标题 + 顶层元素；渲染器在菜单打开前按当前状态构建
public struct MenuModel {
    public var title: String?
    public var elements: [MenuElement]
    /// 渲染远程自定义头像图片所用的连接文件缓存；不涉及远程头像的菜单保持 nil
    public var remoteFiles: RemoteFiles?

    public init(title: String? = nil, elements: [MenuElement], remoteFiles: RemoteFiles? = nil) {
        self.title = title
        self.elements = elements
        self.remoteFiles = remoteFiles
    }

    /// 按语义分段拼接菜单：自动跳过空段，只在相邻非空段之间插入一条分隔线
    public static func sectioned(
        title: String? = nil,
        _ sections: [[MenuElement]],
        remoteFiles: RemoteFiles? = nil
    ) -> MenuModel {
        let nonEmpty = sections.filter { !$0.isEmpty }
        var elements: [MenuElement] = []
        for (index, section) in nonEmpty.enumerated() {
            if index > 0 {
                elements.append(.separator)
            }
            elements.append(contentsOf: section)
        }
        return MenuModel(title: title, elements: elements, remoteFiles: remoteFiles)
    }

    /// 没有任何可见元素时不弹菜单
    public var isEmpty: Bool {
        elements.allSatisfy { element in
            switch element.content {
            case .separator:
                return true
            case .group(_, let children):
                return MenuModel(elements: children).isEmpty
            default:
                return false
            }
        }
    }
}
