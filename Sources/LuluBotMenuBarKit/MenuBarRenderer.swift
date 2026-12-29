#if os(macOS)
import AppKit
import Carbon
import Foundation
import LuluBotCore

/// 菜单栏顶部状态图标与未读数字渲染器（正式 Helper 与开发态 `StatusBarController` 共用唯一实现）
@MainActor
public enum MenuBarStatusRenderer {
    /// 菜单栏状态图标画布边长（pt）
    private static let barIconCanvas = 18
    /// 右下角工作状态像素圆点边长（pt）
    private static let workingBadgeSize = 4
    /// 顶部菜单栏未读数字字号（pt）
    private static let unreadTitleFontSize: CGFloat = 12
    /// 未读数字与左侧小鹿图标之间的舒适间距（窄空格）
    private static let unreadTitleLeadingSpacer = "\u{2009}"
    /// @1x 简化鹿鹿网格（13×14，眼睛镂空）
    private static let grid1x = [
        "F...........F",
        "F.F.......F.F",
        "FFFFF...FFFFF",
        "....F...F....",
        "....FFFFF....",
        "FFFFFFFFFF...",
        "FFFFFFFFFFFF.",
        "...FFFFHHFFFF",
        "...FFFFHHFFFF",
        "...FFFFFFFFF.",
        "...FFFFFFFF..",
        ".....FFFF....",
        ".....FFFF....",
        ".....FFFF....",
    ]

    /// 空闲态单色模板小鹿
    public static let idleIcon: NSImage = makeStatusIcon(hasWorkingBadge: false)
    /// 工作中单色模板小鹿（右下角带工作点）
    public static let workingIcon: NSImage = makeStatusIcon(hasWorkingBadge: true)

    /// 同步顶部状态栏按钮图标与右侧未读数字：
    /// - 图标保持单色 `isTemplate = true`，右下角点表 `hasActiveTasks`；
    /// - `totalUnread > 0` 时在图标右侧显示等宽数字（1–99+），为 0 时收起为纯图标。
    public static func apply(
        to statusItem: NSStatusItem,
        hasActiveTasks: Bool,
        totalUnread: Int
    ) {
        let mode = MenuBarIPC.StatusIconMode.resolve(hasActiveTasks: hasActiveTasks)
        let unreadText = MenuBarIPC.unreadTitle(for: totalUnread)
        guard let button = statusItem.button else { return }

        button.image = mode == .working ? workingIcon : idleIcon
        if unreadText.isEmpty {
            statusItem.length = NSStatusItem.squareLength
            button.attributedTitle = NSAttributedString(string: "")
            button.title = ""
            button.imagePosition = .imageOnly
            button.setAccessibilityTitle(L10n.appName)
        } else {
            statusItem.length = NSStatusItem.variableLength
            let font = NSFont.monospacedDigitSystemFont(ofSize: unreadTitleFontSize, weight: .medium)
            let title = NSAttributedString(
                string: unreadTitleLeadingSpacer + unreadText,
                attributes: [.font: font]
            )
            button.attributedTitle = title
            button.imagePosition = .imageLeft
            button.setAccessibilityTitle(L("\(L10n.appName)，\(unreadText) 条未读", "\(L10n.appName), \(unreadText) unread"))
        }
    }

    private static func makeStatusIcon(hasWorkingBadge: Bool) -> NSImage {
        let image = NSImage(size: NSSize(width: barIconCanvas, height: barIconCanvas))
        for scale in [1, 2] {
            let side = barIconCanvas * scale
            let grid = scale == 2 ? FawnFacePainter.grid : grid1x
            guard let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: side,
                pixelsHigh: side,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            ), let ctx = NSGraphicsContext(bitmapImageRep: rep)?.cgContext else { continue }
            rep.size = NSSize(width: barIconCanvas, height: barIconCanvas)
            ctx.translateBy(x: 0, y: CGFloat(side))
            ctx.scaleBy(x: 1, y: -1)
            let cols = grid[0].count
            let rows = grid.count
            let rect = CGRect(x: (side - cols) / 2, y: (side - rows) / 2, width: cols, height: rows)
            let black = NSColor.black.cgColor
            FawnFacePainter.draw(grid, in: ctx, rect: rect) { "KWH.".contains($0) ? nil : black }
            if hasWorkingBadge {
                let d = workingBadgeSize * scale
                let x = side - d
                let y = side - d
                ctx.setShouldAntialias(false)
                ctx.setFillColor(black)
                ctx.fill(CGRect(x: x + scale, y: y, width: d - 2 * scale, height: d))
                ctx.fill(CGRect(x: x, y: y + scale, width: d, height: d - 2 * scale))
            }
            image.addRepresentation(rep)
        }
        image.isTemplate = true
        image.accessibilityDescription = L10n.appName
        return image
    }
}

/// 菜单栏下拉菜单统一构建器（正式 Helper 与开发态 `StatusBarController` 共用唯一实现）
@MainActor
public enum MenuBarMenuBuilder {
    /// 菜单项左侧头像画布边长（pt，对齐 `DS.Avatar.menuSide` = Mac 18pt）
    public static let itemIconSize: CGFloat = 18
    /// 头像位图渲染倍率（@2x 清晰输出）
    private static let iconScale: CGFloat = 2
    /// 头像缓存最大条目数，超出时重置避免长期运行内存增长
    private static let maxAvatarCacheCount = 128
    /// 鹿鹿头像圆底直径折合的像素网格格数（与 `LuluAvatar` 保持一致）
    private static let luluCircleCells: CGFloat = 27.5
    /// 鹿鹿头像浅品牌色圆底（焦糖色 16% 不透明度）
    private static let luluBackgroundColor = CGColor(srgbRed: 0.69, green: 0.42, blue: 0.19, alpha: 0.16)
    /// 首字母头像焦糖品牌底色（与 `BrandTheme.accent` 同源）
    private static let brandAccentColor = NSColor(srgbRed: 0.69, green: 0.42, blue: 0.19, alpha: 1)
    /// Emoji 头像字号占头像直径比例（对齐 `BotAvatarView.compactEmojiScale`）
    private static let emojiFontRatio: CGFloat = 0.44
    /// 首字母头像字号占头像直径比例（对齐 `BotAvatarView`）
    private static let initialFontRatio: CGFloat = 0.42
    /// 项目图标圆角方形底（浅焦糖，与侧栏 ProjectIcon 浅焦糖底一致）
    private static let projectIconBackgroundColor = CGColor(srgbRed: 0.69, green: 0.42, blue: 0.19, alpha: 0.16)
    /// 项目图标圆角半径占图标边长比例（对齐 `ProjectIcon.cornerRadiusRatio`）
    private static let projectIconCornerRatio: CGFloat = 0.24
    /// 项目图标首字字号占图标边长比例（与侧栏 ProjectIcon 一致的 0.46）
    private static let projectIconInitialFontRatio: CGFloat = 0.46
    /// 空项目名回退文件夹符号占图标边长比例（与侧栏 ProjectIcon 一致的 0.46）
    private static let projectIconSymbolRatio: CGFloat = 0.46

    private static var symbolCache: [String: NSImage] = [:]
    private static var avatarCache: [String: NSImage] = [:]
    private static var projectIconCache: [String: NSImage] = [:]

    /// 填充下拉菜单：打开主窗口 + 全部 Bot（左侧头像 + 名称 + 右侧未读数字）+ 活跃项目 + 设置 + 退出
    public static func populate(
        menu: NSMenu,
        conversations: [MenuBarIPC.ConversationItem],
        projects: [MenuBarIPC.ProjectItem],
        quickEntryHotKey: HotKeyCombo?,
        target: AnyObject,
        openChatAction: Selector,
        openConversationAction: Selector,
        openProjectAction: Selector,
        openSettingsAction: Selector,
        quitAction: Selector
    ) {
        menu.removeAllItems()

        let openItem = NSMenuItem(
            title: L("打开 \(L10n.appName)", "Open \(L10n.appName)"),
            action: openChatAction,
            keyEquivalent: ""
        )
        openItem.target = target
        openItem.apply(hotKey: quickEntryHotKey)
        menu.addItem(openItem)

        if !conversations.isEmpty {
            menu.addItem(.separator())
            for (index, conversation) in conversations.enumerated() {
                let item = NSMenuItem(
                    title: conversation.name,
                    action: openConversationAction,
                    keyEquivalent: ""
                )
                item.target = target
                item.tag = index
                item.image = conversationAvatar(for: conversation)
                // macOS 27 起菜单图片默认隐藏，头像要始终显示
                if #available(macOS 27.0, *) {
                    item.preferredImageVisibility = .visible
                }
                // 工作状态优先占用徽标位，不在工作时显示未读数
                if let activity = conversation.activity {
                    item.badge = NSMenuItemBadge(string: activity)
                } else if conversation.unreadCount > 0 {
                    item.badge = NSMenuItemBadge(count: conversation.unreadCount)
                }
                item.apply(hotKey: conversation.hotKey)
                menu.addItem(item)
            }
        }

        if !projects.isEmpty {
            menu.addItem(.separator())
            for (index, project) in projects.enumerated() {
                let item = NSMenuItem(
                    title: project.name,
                    action: openProjectAction,
                    keyEquivalent: ""
                )
                item.target = target
                item.tag = index
                item.image = projectIcon(name: project.name)
                // macOS 27 起菜单图片默认隐藏，项目图标要始终显示
                if #available(macOS 27.0, *) {
                    item.preferredImageVisibility = .visible
                }
                // 工作状态优先占用徽标位，不在工作时显示未读数
                if let activity = project.activity {
                    item.badge = NSMenuItemBadge(string: activity)
                } else if project.unreadCount > 0 {
                    item.badge = NSMenuItemBadge(count: project.unreadCount)
                }
                menu.addItem(item)
            }
        }

        menu.addItem(.separator())

        let settingsItem = NSMenuItem(
            title: L("设置", "Settings"),
            action: openSettingsAction,
            keyEquivalent: ","
        )
        settingsItem.keyEquivalentModifierMask = [.command]
        settingsItem.target = target
        settingsItem.image = symbol("gearshape")
        menu.addItem(settingsItem)

        let quitItem = NSMenuItem(
            title: L("退出 \(L10n.appName)", "Quit \(L10n.appName)"),
            action: quitAction,
            keyEquivalent: "q"
        )
        quitItem.keyEquivalentModifierMask = [.command]
        quitItem.target = target
        quitItem.image = symbol("power")
        menu.addItem(quitItem)
    }

    /// 渲染单个 Bot 会话的 18×18pt @2x 圆形头像，带内存缓存
    public static func conversationAvatar(for item: MenuBarIPC.ConversationItem) -> NSImage {
        let key = avatarCacheKey(for: item)
        if let cached = avatarCache[key] { return cached }
        if avatarCache.count >= maxAvatarCacheCount {
            avatarCache.removeAll(keepingCapacity: true)
        }

        let image = renderAvatarBitmap(size: itemIconSize) { ctx, bounds in
            drawSingleAvatar(item.singleAvatar, in: bounds, ctx: ctx)
        }
        avatarCache[key] = image
        return image
    }

    /// 绘制 18×18pt @2x 圆角方形项目图标（浅焦糖底 + 焦糖项目名首字，空名回退 `folder.fill`），按项目名缓存
    public static func projectIcon(name: String) -> NSImage {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let cached = projectIconCache[trimmed] { return cached }
        if projectIconCache.count >= maxAvatarCacheCount {
            projectIconCache.removeAll(keepingCapacity: true)
        }
        let image = renderAvatarBitmap(size: itemIconSize) { _, bounds in
            let radius = bounds.width * projectIconCornerRatio
            NSColor(cgColor: projectIconBackgroundColor)?.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
            if let first = trimmed.first {
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: bounds.width * projectIconInitialFontRatio, weight: .semibold),
                    .foregroundColor: brandAccentColor,
                ]
                let str = NSAttributedString(string: String(first).uppercased(), attributes: attrs)
                let size = str.size()
                str.draw(at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2))
                return
            }
            let config = NSImage.SymbolConfiguration(
                pointSize: bounds.width * projectIconSymbolRatio,
                weight: .semibold
            ).applying(NSImage.SymbolConfiguration(paletteColors: [brandAccentColor]))
            guard let glyph = NSImage(systemSymbolName: "folder.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(config) else { return }
            // 与 SwiftUI `Image(systemName:).font(.system(size: size * 0.46, weight: .semibold))` 一致：按符号自然尺寸居中绘制，超界才等比收缩
            let src = glyph.size
            let scale = min(1, bounds.width / max(src.width, 1), bounds.height / max(src.height, 1))
            let size = NSSize(width: src.width * scale, height: src.height * scale)
            let rect = NSRect(
                x: bounds.midX - size.width / 2,
                y: bounds.midY - size.height / 2,
                width: size.width,
                height: size.height
            )
            glyph.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
        }
        projectIconCache[trimmed] = image
        return image
    }

    private static func avatarCacheKey(for item: MenuBarIPC.ConversationItem) -> String {
        "b|\(item.id)|\(item.name)|\(item.avatar ?? "")"
    }

    private static func renderAvatarBitmap(
        size: CGFloat,
        draw: (CGContext, NSRect) -> Void
    ) -> NSImage {
        let pixels = Int(size * iconScale)
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixels,
            pixelsHigh: pixels,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )!
        rep.size = NSSize(width: size, height: size)

        NSGraphicsContext.saveGraphicsState()
        let gfx = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current = gfx
        gfx?.imageInterpolation = .high
        if let ctx = gfx?.cgContext {
            draw(ctx, NSRect(x: 0, y: 0, width: size, height: size))
        }
        NSGraphicsContext.restoreGraphicsState()

        let image = NSImage(size: NSSize(width: size, height: size))
        image.addRepresentation(rep)
        image.isTemplate = false
        return image
    }

    private static func drawSingleAvatar(
        _ descriptor: MenuBarIPC.AvatarDescriptor,
        in rect: NSRect,
        ctx: CGContext
    ) {
        let size = rect.width
        if descriptor.usesLuluAvatar {
            drawLuluAvatar(in: rect, ctx: ctx)
            return
        }

        if let path = descriptor.avatar, path.hasPrefix("/"), let src = NSImage(contentsOfFile: path) {
            ctx.saveGState()
            ctx.addEllipse(in: rect)
            ctx.clip()
            drawAspectFill(src, in: rect)
            ctx.restoreGState()
            return
        }

        if let emoji = descriptor.avatar, !emoji.isEmpty, !emoji.hasPrefix("/") {
            ctx.saveGState()
            NSColor.quaternaryLabelColor.setFill()
            NSBezierPath(ovalIn: rect).fill()
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: size * emojiFontRatio)]
            let str = NSAttributedString(string: emoji, attributes: attrs)
            let s = str.size()
            str.draw(at: NSPoint(x: rect.midX - s.width / 2, y: rect.midY - s.height / 2))
            ctx.restoreGState()
            return
        }

        ctx.saveGState()
        brandAccentColor.setFill()
        NSBezierPath(ovalIn: rect).fill()
        let letter = String(descriptor.name.prefix(1)).uppercased()
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: size * initialFontRatio, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]
        let str = NSAttributedString(string: letter, attributes: attrs)
        let s = str.size()
        str.draw(at: NSPoint(x: rect.midX - s.width / 2, y: rect.midY - s.height / 2))
        ctx.restoreGState()
    }

    /// 按 `LuluAvatar` 比例绘制像素风鹿鹿头像：浅焦糖圆底贴下沿，下半身按圆裁切，上半身鹿角完整不越界
    private static func drawLuluAvatar(in rect: NSRect, ctx: CGContext) {
        let size = rect.width
        let cell = size / CGFloat(FawnFacePainter.rows)
        let circleSize = luluCircleCells * cell
        let rise = size - circleSize
        // CGContext y 向上，圆底贴 rect 底边；翻转后（y 向下）圆底位于 y = rise
        let circleFlipped = CGRect(x: (size - circleSize) / 2, y: rise, width: circleSize, height: circleSize)
        let fawnRect = CGRect(
            x: size / 2 - FawnFacePainter.centroidX * cell,
            y: 0,
            width: CGFloat(FawnFacePainter.columns) * cell,
            height: size
        )

        ctx.saveGState()
        ctx.translateBy(x: rect.minX, y: rect.maxY)
        ctx.scaleBy(x: 1, y: -1)

        ctx.setFillColor(luluBackgroundColor)
        ctx.fillEllipse(in: circleFlipped)

        let clips = [
            CGPath(ellipseIn: circleFlipped, transform: nil),
            CGPath(rect: CGRect(x: 0, y: 0, width: size, height: circleFlipped.midY), transform: nil),
        ]
        for clip in clips {
            ctx.saveGState()
            ctx.addPath(clip)
            ctx.clip()
            FawnFacePainter.drawCharacter(in: ctx, rect: fawnRect)
            ctx.restoreGState()
        }
        ctx.restoreGState()
    }

    /// 居中 aspect-fill 绘制图片，避免非正方形头像拉伸变形
    private static func drawAspectFill(_ image: NSImage, in rect: NSRect) {
        let srcSize = image.size
        guard srcSize.width > 0, srcSize.height > 0 else {
            image.draw(in: rect)
            return
        }
        let scale = max(rect.width / srcSize.width, rect.height / srcSize.height)
        let drawWidth = srcSize.width * scale
        let drawHeight = srcSize.height * scale
        let drawRect = NSRect(
            x: rect.midX - drawWidth / 2,
            y: rect.midY - drawHeight / 2,
            width: drawWidth,
            height: drawHeight
        )
        image.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1)
    }

    public static func symbol(_ name: String, pointSize: CGFloat = 13) -> NSImage? {
        let key = "\(name)-\(pointSize)"
        if let cached = symbolCache[key] { return cached }
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .regular)
        guard let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(config) else {
            return nil
        }
        img.isTemplate = true
        symbolCache[key] = img
        return img
    }
}

public extension NSMenuItem {
    /// 将 Carbon 全局快捷键映射为 NSMenuItem 右对齐快捷键展示（如 ⌥Space、⌥1、⇧⌘A）
    func apply(hotKey: HotKeyCombo?) {
        guard let hotKey, let key = hotKey.menuKeyEquivalent else { return }
        keyEquivalent = key
        var mods: NSEvent.ModifierFlags = []
        if hotKey.modifiers & UInt32(cmdKey) != 0 { mods.insert(.command) }
        if hotKey.modifiers & UInt32(optionKey) != 0 { mods.insert(.option) }
        if hotKey.modifiers & UInt32(controlKey) != 0 { mods.insert(.control) }
        if hotKey.modifiers & UInt32(shiftKey) != 0 { mods.insert(.shift) }
        keyEquivalentModifierMask = mods
    }
}

private extension HotKeyCombo {
    var menuKeyEquivalent: String? {
        switch Int(keyCode) {
        case kVK_Space: return " "
        case kVK_Return: return "\r"
        case kVK_Tab: return "\t"
        case kVK_Delete: return "\u{0008}"
        case kVK_ForwardDelete: return "\u{007F}"
        case kVK_LeftArrow: return String(UnicodeScalar(NSLeftArrowFunctionKey)!)
        case kVK_RightArrow: return String(UnicodeScalar(NSRightArrowFunctionKey)!)
        case kVK_UpArrow: return String(UnicodeScalar(NSUpArrowFunctionKey)!)
        case kVK_DownArrow: return String(UnicodeScalar(NSDownArrowFunctionKey)!)
        case kVK_Escape: return "\u{001B}"
        case kVK_F1: return String(UnicodeScalar(NSF1FunctionKey)!)
        case kVK_F2: return String(UnicodeScalar(NSF2FunctionKey)!)
        case kVK_F3: return String(UnicodeScalar(NSF3FunctionKey)!)
        case kVK_F4: return String(UnicodeScalar(NSF4FunctionKey)!)
        case kVK_F5: return String(UnicodeScalar(NSF5FunctionKey)!)
        case kVK_F6: return String(UnicodeScalar(NSF6FunctionKey)!)
        case kVK_F7: return String(UnicodeScalar(NSF7FunctionKey)!)
        case kVK_F8: return String(UnicodeScalar(NSF8FunctionKey)!)
        case kVK_F9: return String(UnicodeScalar(NSF9FunctionKey)!)
        case kVK_F10: return String(UnicodeScalar(NSF10FunctionKey)!)
        case kVK_F11: return String(UnicodeScalar(NSF11FunctionKey)!)
        case kVK_F12: return String(UnicodeScalar(NSF12FunctionKey)!)
        default:
            let stripped = display.trimmingCharacters(in: CharacterSet(charactersIn: "⌃⌥⇧⌘"))
            guard stripped.count == 1, let ch = stripped.lowercased().first else { return nil }
            return String(ch)
        }
    }
}
#endif
