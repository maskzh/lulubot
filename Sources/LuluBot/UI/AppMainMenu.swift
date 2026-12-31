import AppKit
import LuluBotCore

/// 主菜单项携带的应用快捷键动作（经 `representedObject` 交给 AppDelegate，与窗口快捷键共用同一执行入口）
final class AppMenuCommand: NSObject {
    let action: AppShortcutAction

    init(_ action: AppShortcutAction) {
        self.action = action
    }
}

/// 标准 macOS 应用主菜单栏：文件、编辑、显示、窗口、帮助菜单均绑定真实动作
@MainActor
enum AppMainMenu {
    static func install(on app: NSApplication = .shared, commandTarget: AnyObject, commandAction: Selector) {
        let mainMenu = makeMainMenu(app: app, commandTarget: commandTarget, commandAction: commandAction)
        app.mainMenu = mainMenu
    }

    static func makeMainMenu(
        app: NSApplication,
        commandTarget: AnyObject,
        commandAction: Selector
    ) -> NSMenu {
        let mainMenu = NSMenu()
        mainMenu.addItem(makeAppMenuItem(app: app, commandTarget: commandTarget, commandAction: commandAction))
        mainMenu.addItem(makeFileMenuItem(commandTarget: commandTarget, commandAction: commandAction))
        mainMenu.addItem(makeEditMenuItem())
        mainMenu.addItem(makeViewMenuItem(commandTarget: commandTarget, commandAction: commandAction))
        mainMenu.addItem(makeWindowMenuItem(app: app))
        mainMenu.addItem(makeHelpMenuItem(app: app, commandTarget: commandTarget, commandAction: commandAction))
        return mainMenu
    }

    /// 构造绑定到统一执行入口的菜单项（键位与 `KeyboardShortcutMatcher` 保持一致）
    private static func commandItem(
        title: String,
        action: AppShortcutAction,
        keyEquivalent: String,
        modifiers: NSEvent.ModifierFlags = [.command],
        target: AnyObject,
        selector: Selector
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: keyEquivalent)
        item.keyEquivalentModifierMask = modifiers
        item.target = target
        item.representedObject = AppMenuCommand(action)
        return item
    }

    private static func makeAppMenuItem(
        app: NSApplication,
        commandTarget: AnyObject,
        commandAction: Selector
    ) -> NSMenuItem {
        let appName = L10n.appName
        let item = NSMenuItem()
        let menu = NSMenu(title: appName)

        let about = NSMenuItem(
            title: L("关于 \(appName)", "About \(appName)"),
            action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
            keyEquivalent: ""
        )
        about.target = app
        menu.addItem(about)
        menu.addItem(.separator())

        let settings = commandItem(
            title: L("设置", "Settings"),
            action: .openSettings,
            keyEquivalent: ",",
            target: commandTarget,
            selector: commandAction
        )
        menu.addItem(settings)
        menu.addItem(.separator())

        let servicesItem = NSMenuItem(title: L("服务", "Services"), action: nil, keyEquivalent: "")
        let servicesMenu = NSMenu(title: L("服务", "Services"))
        servicesItem.submenu = servicesMenu
        app.servicesMenu = servicesMenu
        menu.addItem(servicesItem)
        menu.addItem(.separator())

        let hide = NSMenuItem(
            title: L("隐藏 \(appName)", "Hide \(appName)"),
            action: #selector(NSApplication.hide(_:)),
            keyEquivalent: "h"
        )
        hide.target = app
        menu.addItem(hide)

        let hideOthers = NSMenuItem(
            title: L("隐藏其他", "Hide Others"),
            action: #selector(NSApplication.hideOtherApplications(_:)),
            keyEquivalent: "h"
        )
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        hideOthers.target = app
        menu.addItem(hideOthers)

        let showAll = NSMenuItem(
            title: L("全部显示", "Show All"),
            action: #selector(NSApplication.unhideAllApplications(_:)),
            keyEquivalent: ""
        )
        showAll.target = app
        menu.addItem(showAll)
        menu.addItem(.separator())

        let quit = NSMenuItem(
            title: L("退出 \(appName)", "Quit \(appName)"),
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        quit.target = app
        menu.addItem(quit)

        item.submenu = menu
        return item
    }

    /// 文件菜单：新建会话 / 开启新话题 / 新建项目 / 新建 Bot（关闭与退出保留在窗口与应用菜单）
    private static func makeFileMenuItem(commandTarget: AnyObject, commandAction: Selector) -> NSMenuItem {
        let item = NSMenuItem()
        let menu = NSMenu(title: L("文件", "File"))
        menu.addItem(commandItem(
            title: L("新建会话", "New Session"),
            action: .newThread,
            keyEquivalent: "n",
            target: commandTarget,
            selector: commandAction
        ))
        menu.addItem(commandItem(
            title: L("开启新话题", "New Topic"),
            action: .newTopic,
            keyEquivalent: "n",
            modifiers: [.command, .option],
            target: commandTarget,
            selector: commandAction
        ))
        menu.addItem(.separator())
        menu.addItem(commandItem(
            title: L("新建项目", "New Project"),
            action: .newProject,
            keyEquivalent: "n",
            modifiers: [.command, .shift],
            target: commandTarget,
            selector: commandAction
        ))
        menu.addItem(commandItem(
            title: L("新建 Bot", "New Bot"),
            action: .newBot,
            keyEquivalent: "n",
            modifiers: [.command, .control],
            target: commandTarget,
            selector: commandAction
        ))
        item.submenu = menu
        return item
    }

    private static func makeEditMenuItem() -> NSMenuItem {
        let item = NSMenuItem()
        let menu = NSMenu(title: L("编辑", "Edit"))

        menu.addItem(NSMenuItem(title: L("撤销", "Undo"), action: Selector(("undo:")), keyEquivalent: "z"))
        let redo = NSMenuItem(title: L("重做", "Redo"), action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        menu.addItem(redo)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: L("剪切", "Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        menu.addItem(NSMenuItem(title: L("拷贝", "Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        menu.addItem(NSMenuItem(title: L("粘贴", "Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        menu.addItem(NSMenuItem(title: L("删除", "Delete"), action: #selector(NSText.delete(_:)), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: L("全选", "Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))

        item.submenu = menu
        return item
    }

    private static func makeViewMenuItem(commandTarget: AnyObject, commandAction: Selector) -> NSMenuItem {
        let item = NSMenuItem()
        let menu = NSMenu(title: L("显示", "View"))

        menu.addItem(commandItem(
            title: L("放大", "Zoom In"),
            action: .increaseFontSize,
            keyEquivalent: "+",
            target: commandTarget,
            selector: commandAction
        ))
        menu.addItem(commandItem(
            title: L("缩小", "Zoom Out"),
            action: .decreaseFontSize,
            keyEquivalent: "-",
            target: commandTarget,
            selector: commandAction
        ))
        menu.addItem(commandItem(
            title: L("实际大小", "Actual Size"),
            action: .resetFontSize,
            keyEquivalent: "0",
            target: commandTarget,
            selector: commandAction
        ))
        menu.addItem(.separator())

        // 标准 toggleFullScreen 菜单项：AppKit 原生同时响应 ⌃⌘F 与 🌐F，并随全屏状态自动切换文案与可用性
        let fullScreen = NSMenuItem(
            title: L("进入全屏幕", "Enter Full Screen"),
            action: #selector(NSWindow.toggleFullScreen(_:)),
            keyEquivalent: "f"
        )
        fullScreen.keyEquivalentModifierMask = [.command, .control]
        menu.addItem(fullScreen)

        item.submenu = menu
        return item
    }

    private static func makeWindowMenuItem(app: NSApplication) -> NSMenuItem {
        let item = NSMenuItem()
        let menu = NSMenu(title: L("窗口", "Window"))

        menu.addItem(NSMenuItem(title: L("关闭", "Close"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
        menu.addItem(NSMenuItem(title: L("最小化", "Minimize"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m"))
        menu.addItem(NSMenuItem(title: L("缩放", "Zoom"), action: #selector(NSWindow.performZoom(_:)), keyEquivalent: ""))
        menu.addItem(.separator())

        let bringAll = NSMenuItem(
            title: L("前置全部窗口", "Bring All to Front"),
            action: #selector(NSApplication.arrangeInFront(_:)),
            keyEquivalent: ""
        )
        bringAll.target = app
        menu.addItem(bringAll)

        app.windowsMenu = menu
        item.submenu = menu
        return item
    }

    private static func makeHelpMenuItem(app: NSApplication, commandTarget: AnyObject, commandAction: Selector) -> NSMenuItem {
        let item = NSMenuItem()
        let menu = NSMenu(title: L("帮助", "Help"))
        menu.addItem(commandItem(
            title: L("快捷键", "Keyboard Shortcuts"),
            action: .showShortcuts,
            keyEquivalent: "/",
            target: commandTarget,
            selector: commandAction
        ))
        app.helpMenu = menu
        item.submenu = menu
        return item
    }
}
