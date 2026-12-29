import Foundation

/// 与 AppKit / Carbon 解耦的修饰键集合（自动忽略 CapsLock、Fn、NumericPad 等无关标志，避免 macOS 方向键匹配失效）
public struct ShortcutModifiers: OptionSet, Hashable, Sendable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    public static let command = ShortcutModifiers(rawValue: 1 << 0)
    public static let control = ShortcutModifiers(rawValue: 1 << 1)
    public static let option = ShortcutModifiers(rawValue: 1 << 2)
    public static let shift = ShortcutModifiers(rawValue: 1 << 3)
}

/// 跨浮层/下拉菜单统一的列表键盘导航语义（`@` 菜单、`+` 菜单、`⌘K` 更多菜单共用）
public enum ListNavigationAction: Equatable, Sendable {
    case moveUp
    case moveDown
    case confirm
    case cancel
    case expand
    case collapse
}

/// 窗口与全局（应用内）语义快捷键动作
public enum AppShortcutAction: Equatable, Sendable {
    case openSettings
    case closeWindow
    case quitApp
    case toggleMoreMenu
    case toggleAddMenu
    case showShortcuts
    case togglePopoutWindow
    /// 打开会话终端（有 Rex 用 Rex，否则回退系统终端）
    case openSessionTerminal
    /// 开启新话题（⌥⌘N，仅主会话）
    case newTopic
    /// 新建会话（⌘N）
    case newThread
    /// 独立 Bot 窗口置于最前 / 取消置顶
    case toggleWindowPin
    case focusComposer
    /// 聚焦侧栏全局搜索框（仅主窗口）
    case focusSidebarSearch
    case stopRunningTask
    /// 切换主窗口一级入口（0 对话 / 1 项目 / 2 制品）
    case selectMainSection(Int)
    /// 切换项目独立窗口指定序号的会话（⌘1–9）
    case selectProjectThreadIndex(Int)
    case selectPreviousBot
    case selectNextBot
    case selectSettingsTab(Int)
    /// 放大对话字号（⌘+ / ⌘=）
    case increaseFontSize
    /// 缩小对话字号（⌘-）
    case decreaseFontSize
    /// 恢复默认对话字号（⌘0）
    case resetFontSize
}

/// 输入框标准编辑增强动作（补齐 NSTextView 默认未绑定的终端/Emacs 常用控制键）
public enum ComposerEditAction: Equatable, Sendable {
    /// `⌃J` 换行（与 `⇧↩` / `⌥↩` 一致）
    case insertNewline
    /// `⌃W` 向后删词
    case deleteWordBackward
    /// `⌃U` 删除至行首
    case deleteToBeginningOfLine
}

/// 窗口类型上下文，决定同一快捷键（如 `⌘1`–`⌘3`、`⌘K`）在不同窗口的归属
public enum AppShortcutScope: Equatable, Sendable {
    case mainChat
    case standaloneBot
    /// 项目独立窗口（左侧项目会话列表 + 右侧聊天区）
    case standaloneProject
    case settings
    case other
}

/// 设置页/快捷键一览项（单一数据源，每项可包含一个或多个等价快捷键分组）
public struct ShortcutReferenceItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let shortcuts: [String]

    public init(id: String, title: String, shortcuts: [String]) {
        self.id = id
        self.title = title
        self.shortcuts = shortcuts
    }
}

/// 快捷键一览表分组
public struct ShortcutReferenceSection: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let items: [ShortcutReferenceItem]

    public init(id: String, title: String, items: [ShortcutReferenceItem]) {
        self.id = id
        self.title = title
        self.items = items
    }
}

/// 集中式快捷键解析与规范表（纯逻辑，零 AppKit 依赖，可直接单测）
public enum KeyboardShortcutMatcher {
    /// 常用 macOS 虚拟键码（与 Carbon HIToolbox kVK_* 保持一致）
    public enum KeyCode {
        public static let ansiW: UInt16 = 13
        public static let ansiR: UInt16 = 15
        public static let ansiF: UInt16 = 3
        public static let ansiT: UInt16 = 17
        public static let ansiEqual: UInt16 = 24
        public static let ansiMinus: UInt16 = 27
        public static let ansi0: UInt16 = 29
        public static let ansiRightBracket: UInt16 = 30
        public static let ansiO: UInt16 = 31
        public static let ansiU: UInt16 = 32
        public static let ansiLeftBracket: UInt16 = 33
        public static let ansiP: UInt16 = 35
        public static let returnKey: UInt16 = 36
        public static let ansiJ: UInt16 = 38
        public static let ansiComma: UInt16 = 43
        public static let ansiSlash: UInt16 = 44
        public static let ansiN: UInt16 = 45
        public static let ansiPeriod: UInt16 = 47
        public static let tab: UInt16 = 48
        public static let escape: UInt16 = 53
        public static let keypadPlus: UInt16 = 69
        public static let keypadEnter: UInt16 = 76
        public static let keypadMinus: UInt16 = 78
        public static let keypad0: UInt16 = 82
        public static let leftArrow: UInt16 = 123
        public static let rightArrow: UInt16 = 124
        public static let downArrow: UInt16 = 125
        public static let upArrow: UInt16 = 126
    }

    /// 解析输入框内的标准编辑控制键：`⌃J` 换行、`⌃W` 删词、`⌃U` 删到行首
    /// （`⌃A`/`⌃E`/`⌃F`/`⌃B`/`⌃P`/`⌃N`/`⌃K`/`⌃D`/`⌃H`/`⌃Y` 由系统 `NSTextView` 原生提供）
    public static func composerEditAction(
        keyCode: UInt16,
        characters: String?,
        modifiers: ShortcutModifiers
    ) -> ComposerEditAction? {
        guard modifiers == .control else { return nil }
        let lower = characters?.lowercased()
        if lower == "j" || (lower == nil && keyCode == KeyCode.ansiJ) {
            return .insertNewline
        }
        if lower == "w" || (lower == nil && keyCode == KeyCode.ansiW) {
            return .deleteWordBackward
        }
        if lower == "u" || (lower == nil && keyCode == KeyCode.ansiU) {
            return .deleteToBeginningOfLine
        }
        return nil
    }

    /// 解析列表/菜单内的导航按键：统一支持方向键与 macOS 经典的 `⌃P` / `⌃N` / `⌃[`（兼容中文输入法）
    public static func listNavigation(
        keyCode: UInt16,
        characters: String?,
        modifiers: ShortcutModifiers,
        acceptTab: Bool = false,
        acceptHorizontal: Bool = false
    ) -> ListNavigationAction? {
        let lower = characters?.lowercased()

        // macOS / Emacs 风格控制键导航：⌃P 上移、⌃N 下移、⌃[ 取消
        if modifiers == .control {
            if lower == "p" || (lower == nil && keyCode == KeyCode.ansiP) { return .moveUp }
            if lower == "n" || (lower == nil && keyCode == KeyCode.ansiN) { return .moveDown }
            if lower == "[" || lower == "【" || keyCode == KeyCode.ansiLeftBracket { return .cancel }
            return nil
        }

        // 无修饰键时的方向键、回车、Tab、Esc
        guard modifiers.isEmpty else { return nil }
        switch keyCode {
        case KeyCode.upArrow:
            return .moveUp
        case KeyCode.downArrow:
            return .moveDown
        case KeyCode.returnKey, KeyCode.keypadEnter:
            return .confirm
        case KeyCode.tab where acceptTab:
            return .confirm
        case KeyCode.escape:
            return .cancel
        case KeyCode.rightArrow where acceptHorizontal:
            return .expand
        case KeyCode.leftArrow where acceptHorizontal:
            return .collapse
        default:
            return nil
        }
    }

    /// 解析应用内窗口级快捷键（`⌘,`、`⌘W`、`⌘Q`、`⌘K`、`⌘L`、`⌘.`、`⌘1`–`⌘9`、`⌃Tab`/`⌘⇧[`/`⌘⇧]` 等，兼容中文输入法标点）
    /// 是否为聊天类窗口作用域（主窗口 / Bot 独立窗口 / 项目独立窗口）
    private static func isChatWindowScope(_ scope: AppShortcutScope) -> Bool {
        switch scope {
        case .mainChat, .standaloneBot, .standaloneProject: return true
        case .settings, .other: return false
        }
    }

    public static func appAction(
        keyCode: UInt16,
        characters: String?,
        modifiers: ShortcutModifiers,
        scope: AppShortcutScope
    ) -> AppShortcutAction? {
        let lower = characters?.lowercased()
        let isChatScope = isChatWindowScope(scope)

        // 主窗口与项目独立窗口切换上一个 / 下一个会话：⌃Tab / ⌃⇧Tab 或 ⌘⇧[ / ⌘⇧]
        if scope == .mainChat || scope == .standaloneProject {
            if keyCode == KeyCode.tab {
                if modifiers == .control { return .selectNextBot }
                if modifiers == [.control, .shift] { return .selectPreviousBot }
            }
            if modifiers == [.command, .shift] {
                if lower == "[" || lower == "{" || lower == "【" || keyCode == KeyCode.ansiLeftBracket {
                    return .selectPreviousBot
                }
                if lower == "]" || lower == "}" || lower == "】" || keyCode == KeyCode.ansiRightBracket {
                    return .selectNextBot
                }
            }
        }

        // 聊天窗口（主窗口 / 独立窗口）当前 Bot 快捷动作：⌥⌘O 独立/主窗口、⌥⌘T 打开会话终端、⌥⌘N 开启新话题、⌘N 新建会话
        if isChatScope {
            if modifiers == [.command, .option] {
                if lower == "o" || keyCode == KeyCode.ansiO {
                    return .togglePopoutWindow
                }
                if lower == "t" || keyCode == KeyCode.ansiT {
                    return .openSessionTerminal
                }
                if lower == "n" || keyCode == KeyCode.ansiN {
                    return .newTopic
                }
            }
            if modifiers == .command, lower == "n" || keyCode == KeyCode.ansiN {
                return .newThread
            }
        }

        // 独立窗口（Bot / 项目）置顶：⌥⌘P（主窗口没有置顶，不响应）
        if scope == .standaloneBot || scope == .standaloneProject, modifiers == [.command, .option],
           lower == "p" || keyCode == KeyCode.ansiP {
            return .toggleWindowPin
        }

        // 聊天窗口（主窗口 / 独立窗口）字号缩放：⌘+（含 ⌘= 与 ⌘⇧=）、⌘-、⌘0
        if isChatScope {
            if modifiers == .command || modifiers == [.command, .shift] {
                if lower == "+" || lower == "=" || keyCode == KeyCode.ansiEqual || keyCode == KeyCode.keypadPlus {
                    return .increaseFontSize
                }
            }
            if modifiers == .command {
                if lower == "-" || keyCode == KeyCode.ansiMinus || keyCode == KeyCode.keypadMinus {
                    return .decreaseFontSize
                }
                if lower == "0" || keyCode == KeyCode.ansi0 || keyCode == KeyCode.keypad0 {
                    return .resetFontSize
                }
            }
        }

        guard modifiers == .command else { return nil }

        if lower == "," || lower == "，" || keyCode == KeyCode.ansiComma {
            return .openSettings
        }
        if lower == "w" {
            return .closeWindow
        }
        if lower == "q" {
            return .quitApp
        }
        if lower == "k", isChatScope {
            return .toggleMoreMenu
        }
        if lower == "u", isChatScope {
            return .toggleAddMenu
        }
        if (lower == "/" || lower == "、" || keyCode == KeyCode.ansiSlash), isChatScope {
            return .showShortcuts
        }
        if lower == "l", isChatScope {
            return .focusComposer
        }
        if lower == "f" || keyCode == KeyCode.ansiF, scope == .mainChat {
            return .focusSidebarSearch
        }
        if (lower == "." || lower == "。" || keyCode == KeyCode.ansiPeriod), isChatScope {
            return .stopRunningTask
        }

        if let lower, let digit = Int(lower), (1...9).contains(digit) {
            switch scope {
            case .mainChat where (1...3).contains(digit):
                return .selectMainSection(digit - 1)
            case .standaloneProject:
                return .selectProjectThreadIndex(digit - 1)
            case .settings where (1...3).contains(digit):
                return .selectSettingsTab(digit - 1)
            default:
                return nil
            }
        }

        return nil
    }

    /// 快捷键一览表分组（供「更多 → 快捷键」纯展示面板使用）
    /// - Parameter rexInstalled: 有 Rex 时仅展示 Rex 入口；未安装 Rex 时仅展示终端入口（两种情况统一为 ⌥⌘T）
    public static func referenceSections(quickEntryDisplay: String, rexInstalled: Bool = true) -> [ShortcutReferenceSection] {
        var botActionItems = [
            ShortcutReferenceItem(id: "popout", title: L("在新窗口 / 主窗口中打开", "Open in New / Main Window"), shortcuts: ["⌥⌘O"]),
        ]
        switch SessionTerminalEntry.resolve(isRexInstalled: rexInstalled, platform: .macOS) {
        case .rex:
            botActionItems.append(ShortcutReferenceItem(id: "rex", title: SessionTerminalEntry.rex.openTitle, shortcuts: ["⌥⌘T"]))
        case .terminal, nil:
            botActionItems.append(ShortcutReferenceItem(
                id: "terminal",
                title: SessionTerminalEntry.terminal.openTitle,
                shortcuts: ["⌥⌘T"]
            ))
        }
        botActionItems.append(ShortcutReferenceItem(id: "new-topic", title: L("开启新话题", "New Topic"), shortcuts: ["⌥⌘N"]))
        botActionItems.append(ShortcutReferenceItem(id: "new-thread", title: L("新建会话", "New Session"), shortcuts: ["⌘N"]))
        botActionItems.append(ShortcutReferenceItem(id: "pin", title: L("置于最前 / 取消置顶（独立窗口）", "Pin on Top / Unpin (Standalone Window)"), shortcuts: ["⌥⌘P"]))
        return [
            ShortcutReferenceSection(
                id: "window",
                title: L("窗口与全局", "Window & Global"),
                items: [
                    ShortcutReferenceItem(id: "global-open", title: L("打开 / 隐藏主窗口", "Toggle Main Window"), shortcuts: [quickEntryDisplay]),
                    ShortcutReferenceItem(id: "switch-section", title: L("切换入口：对话 / 项目 / 制品", "Switch Section: Chats / Projects / Artifacts"), shortcuts: ["⌘1", "⌘2", "⌘3"]),
                    ShortcutReferenceItem(id: "switch-bot", title: L("切换对话（主窗口）", "Switch Chat (Main Window)"), shortcuts: ["⌃Tab", "⌃⇧Tab"]),
                    ShortcutReferenceItem(id: "switch-project-thread", title: L("切换会话（项目窗口）", "Switch Session (Project Window)"), shortcuts: ["⌘1–9"]),
                    ShortcutReferenceItem(id: "search", title: L("全局搜索（聚焦侧栏搜索框）", "Search (Focus Sidebar Search)"), shortcuts: ["⌘F"]),
                    ShortcutReferenceItem(id: "more", title: L("展开「更多」菜单", "Open More Menu"), shortcuts: ["⌘K"]),
                    ShortcutReferenceItem(id: "shortcuts", title: L("快捷键一览", "Keyboard Shortcuts"), shortcuts: ["⌘/"]),
                    ShortcutReferenceItem(id: "settings", title: L("应用设置", "Settings"), shortcuts: ["⌘,"]),
                    ShortcutReferenceItem(id: "close", title: L("关闭当前窗口", "Close Window"), shortcuts: ["⌘W"])
                ]
            ),
            ShortcutReferenceSection(
                id: "bot-actions",
                title: L("当前 Bot", "Current Bot"),
                items: botActionItems
            ),
            ShortcutReferenceSection(
                id: "composer",
                title: L("对话与菜单", "Chat & Menus"),
                items: [
                    ShortcutReferenceItem(id: "send", title: L("发送消息", "Send Message"), shortcuts: ["↩", "⌘↩"]),
                    ShortcutReferenceItem(id: "newline", title: L("换行", "New Line"), shortcuts: ["⇧↩", "⌃J"]),
                    ShortcutReferenceItem(id: "add-menu", title: L("添加内容（+ 菜单）", "Add Content (+ Menu)"), shortcuts: ["⌘U"]),
                    ShortcutReferenceItem(id: "list-nav", title: L("菜单上下选择（@ / + / 更多）", "Navigate Menu (@ / + / More)"), shortcuts: ["↑ ↓", "⌃P ⌃N"]),
                    ShortcutReferenceItem(id: "focus", title: L("聚焦输入框", "Focus Input"), shortcuts: ["⌘L"]),
                    ShortcutReferenceItem(id: "font-size", title: L("放大 / 缩小 / 重置字号", "Zoom Text In / Out / Reset"), shortcuts: ["⌘+", "⌘-", "⌘0"]),
                    ShortcutReferenceItem(id: "stop", title: L("停止当前回复", "Stop Current Reply"), shortcuts: ["⌘."])
                ]
            ),
            ShortcutReferenceSection(
                id: "editing",
                title: L("输入框文本编辑", "Input Text Editing"),
                items: [
                    ShortcutReferenceItem(id: "line-bounds", title: L("跳至行首 / 行尾", "Start / End of Line"), shortcuts: ["⌃A", "⌃E"]),
                    ShortcutReferenceItem(id: "delete-word", title: L("向后删词", "Delete Word Backward"), shortcuts: ["⌃W", "⌥⌫"]),
                    ShortcutReferenceItem(id: "delete-line", title: L("删至行首 / 行尾", "Delete to Start / End of Line"), shortcuts: ["⌃U", "⌃K"])
                ]
            )
        ]
    }
}
