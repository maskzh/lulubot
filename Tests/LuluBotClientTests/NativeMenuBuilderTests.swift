#if canImport(AppKit)
import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import LuluBotKit
import SwiftUI
import Testing

@MainActor
@Suite("原生菜单构建")
struct NativeMenuBuilderTests {
    @Test("删除类菜单项的图标与文字一样标红，普通项图标保持模板色")
    func destructiveItemIconIsRed() throws {
        let menu = NativeMenuBuilder.nsMenu(MenuModel(elements: [
            .action(title: "在新窗口中打开", icon: .systemImage("macwindow")) {},
            .action(title: "删除群聊", icon: .systemImage("trash"), role: .destructive) {}
        ]))
        let normal = try #require(menu.items.first { $0.title == "在新窗口中打开" }?.image)
        let destructive = try #require(menu.items.first { $0.title == "删除群聊" }?.image)
        #expect(normal.isTemplate)
        #expect(!destructive.isTemplate)
        #expect(Self.hasRedPixel(destructive))
    }

    @Test("成员菜单每项显示圆形头像：Lead 带副标题与金星，普通成员只有头像，均为原色位图且画布一致")
    func memberMenuAvatarRendering() throws {
        let lead = ProjectMember(
            bot: Bot(id: "lead", name: "总管", agentId: "codex", workspacePath: "/tmp/lead"),
            role: .lead
        )
        let other = ProjectMember(
            bot: Bot(id: "other", name: "成员", agentId: "codex", workspacePath: "/tmp/other"),
            role: .invited
        )
        let menu = NativeMenuBuilder.nsMenu(ProjectNewThreadMenu.model(members: [lead, other]) { _ in })
        #expect(menu.items.count == 3)
        #expect(menu.items[1].isSeparatorItem)

        let leadItem = menu.items[0]
        #expect(leadItem.title == "总管")
        #expect(leadItem.subtitle == L("负责人", "Lead"))
        let leadImage = try #require(leadItem.image)
        #expect(!leadImage.isTemplate)
        #expect(Self.hasOpaquePixel(leadImage))
        #expect(Self.hasGoldPixel(leadImage))

        let otherItem = menu.items[2]
        #expect(otherItem.title == "成员")
        let otherImage = try #require(otherItem.image)
        #expect(!otherImage.isTemplate)
        #expect(Self.hasOpaquePixel(otherImage))
        #expect(!Self.hasGoldPixel(otherImage))

        let canvas = DS.Avatar.menuSide + DS.Avatar.menuCanvasInset * 2
        #expect(leadImage.size == NSSize(width: canvas, height: canvas))
        #expect(otherImage.size == NSSize(width: canvas, height: canvas))
    }

    @Test("自定义头像图片经 remoteFiles 回调优先加载并按原色渲染")
    func customAvatarUsesRemoteFilesLoader() throws {
        let files = RemoteFiles()
        let originalForFiles = BotAvatarImages.loadForFiles
        let originalLoad = BotAvatarImages.load
        defer {
            BotAvatarImages.loadForFiles = originalForFiles
            BotAvatarImages.load = originalLoad
        }
        var requested: [(path: String, files: RemoteFiles)] = []
        var fallbackCalled = false
        BotAvatarImages.loadForFiles = { path, remoteFiles, _ in
            requested.append((path, remoteFiles))
            return Image(nsImage: Self.solidImage(color: Self.customAvatarGreen))
        }
        BotAvatarImages.load = { _, _ in
            fallbackCalled = true
            return nil
        }
        let bot = Bot(
            id: "img",
            name: "图片",
            agentId: "codex",
            workspacePath: "/tmp/img",
            avatar: "/avatars/img.png"
        )
        let member = ProjectMember(bot: bot, role: .invited)
        let menu = NativeMenuBuilder.nsMenu(
            ProjectNewThreadMenu.model(members: [member], remoteFiles: files) { _ in }
        )
        let image = try #require(menu.items.first?.image)
        #expect(requested.count == 1)
        #expect(requested.first?.path == "/avatars/img.png")
        #expect(requested.first?.files === files)
        #expect(!fallbackCalled)
        #expect(!image.isTemplate)
        #expect(Self.hasPixel(image) { color in
            color.greenComponent > 0.6 && color.redComponent < 0.4 && color.blueComponent < 0.4
        })
    }

    @Test("Mac 新建项目负责人下拉菜单为每个候选渲染原色头像、显式可见并同步选中项")
    func projectLeadPopUpMenuRendersAvatarsAndSelection() throws {
        let files = RemoteFiles()
        let originalForFiles = BotAvatarImages.loadForFiles
        defer { BotAvatarImages.loadForFiles = originalForFiles }
        var loadedPaths: [String] = []
        BotAvatarImages.loadForFiles = { path, remoteFiles, _ in
            guard remoteFiles === files else { return nil }
            loadedPaths.append(path)
            return Image(nsImage: Self.solidImage(color: Self.customAvatarGreen))
        }

        let lulu = Bot(id: "lulu", name: "Lulu", agentId: "codex", workspacePath: "/tmp/lulu", avatar: Bot.luluAvatar)
        let custom = Bot(id: "custom", name: "设计师", agentId: "codex", workspacePath: "/tmp/custom", avatar: "/avatars/custom.png")
        let button = NSPopUpButton(frame: .zero, pullsDown: false)

        ProjectLeadPopUpMenu.populate(
            button,
            candidates: [lulu, custom],
            leadChoice: .existing(custom.id),
            remoteFiles: files
        )

        // 两个候选 + 分隔线 + 「新建负责人」
        #expect(button.numberOfItems == 4)
        #expect((button.selectedItem?.representedObject as? ProjectLeadChoice) == .existing(custom.id))
        #expect(loadedPaths == ["/avatars/custom.png"])

        let canvas = DS.Avatar.menuSide + DS.Avatar.menuCanvasInset * 2
        for (idx, bot) in [lulu, custom].enumerated() {
            let item = try #require(button.item(at: idx))
            #expect(item.title == bot.name)
            #expect((item.representedObject as? ProjectLeadChoice) == .existing(bot.id))
            let image = try #require(item.image)
            #expect(!image.isTemplate)
            #expect(image.size == NSSize(width: canvas, height: canvas))
            #expect(Self.hasOpaquePixel(image))
            if #available(macOS 27.0, *) {
                #expect(item.preferredImageVisibility == .visible)
            }
        }
        let customImage = try #require(button.item(at: 1)?.image)
        #expect(Self.hasPixel(customImage) { color in
            color.greenComponent > 0.6 && color.redComponent < 0.4 && color.blueComponent < 0.4
        })
        #expect(button.item(at: 2)?.isSeparatorItem == true)
        #expect((button.item(at: 3)?.representedObject as? ProjectLeadChoice) == .new)

        // 选中「新建负责人」时下拉框选中最后一项
        ProjectLeadPopUpMenu.populate(button, candidates: [lulu, custom], leadChoice: .new, remoteFiles: files)
        #expect((button.selectedItem?.representedObject as? ProjectLeadChoice) == .new)

        // 签名必须覆盖外观深浅色与远程文件版本，保证切换主题或异步头像就绪后重建菜单
        let lightSig = ProjectLeadPopUpMenu.signature(candidates: [lulu, custom], leadChoice: .existing(custom.id), isDark: false, remoteFilesRevision: 0)
        let darkSig = ProjectLeadPopUpMenu.signature(candidates: [lulu, custom], leadChoice: .existing(custom.id), isDark: true, remoteFilesRevision: 0)
        let revSig = ProjectLeadPopUpMenu.signature(candidates: [lulu, custom], leadChoice: .existing(custom.id), isDark: false, remoteFilesRevision: 1)
        #expect(lightSig != darkSig)
        #expect(lightSig != revSig)
    }

    @Test("Mac 新建项目表单隐藏冗余左侧标签，名称与目录占位文字均使用浅色提示样式且负责人下拉框带头像")
    func macProjectCreateFormPlaceholdersAndLeadPopup() throws {
        let session = EngineSession(client: EngineClient(endpoint: .unix(path: "/tmp/unused-project-form-test.sock"), kind: .mobile))
        let lulu = Bot(id: "lulu", name: "Lulu", agentId: "codex", workspacePath: "/tmp/lulu", avatar: Bot.luluAvatar)
        session.mirror.apply(.bots([lulu]))
        let form = ProjectCreateForm(session: session, onSubmit: { _, _, _, _ in false }, onCancel: {})
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 380),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let host = NSHostingController(rootView: form)
        window.contentViewController = host
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))

        var fields: [NSTextField] = []
        var popups: [NSPopUpButton] = []
        func collect(_ view: NSView) {
            if let tf = view as? NSTextField, tf.isEditable { fields.append(tf) }
            if let pop = view as? NSPopUpButton { popups.append(pop) }
            for sub in view.subviews { collect(sub) }
        }
        collect(host.view)

        #expect(fields.count == 2)
        #expect(fields.contains { field in
            let prompt = field.placeholderAttributedString?.string
            return prompt == "留空则使用 ~/Documents/LuluBot/<项目名>" || prompt == "Leave blank to use ~/Documents/LuluBot/<project name>"
        })
        for field in fields {
            let attr = try #require(field.placeholderAttributedString)
            let color = try #require(attr.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor)
            let srgb = try #require(color.usingColorSpace(.sRGB))
            #expect(srgb.alphaComponent < 0.5)
        }
        let popup = try #require(popups.first)
        // 候选 Lulu + 分隔线 + 「新建负责人」
        #expect(popup.numberOfItems == 3)
        let image = try #require(popup.item(at: 0)?.image)
        #expect(!image.isTemplate)
    }

    @Test("非 cell 整屏宿主必须走脱离宿主的局部快照预览，并按容器边界裁切外扩留白")
    func detachedSnapshotPreviewGeometryForNonCellHost() {
        #expect(!NativeContextMenuPreviewGeometry.usesDetachedSnapshot(isCellHost: true))
        #expect(NativeContextMenuPreviewGeometry.usesDetachedSnapshot(isCellHost: false))

        let container = CGRect(x: 0, y: 0, width: 400, height: 800)
        // 常规位置卡片：四周均匀外扩 8pt，避免圆角裁切底部文字
        let middle = NativeContextMenuPreviewGeometry.snapshotRect(
            anchorRect: CGRect(x: 24, y: 120, width: 168, height: 220),
            containerBounds: container
        )
        #expect(middle == CGRect(x: 16, y: 112, width: 184, height: 236))

        // 贴边卡片：外扩部分自动裁切在容器内，不越界
        let edge = NativeContextMenuPreviewGeometry.snapshotRect(
            anchorRect: CGRect(x: 4, y: 2, width: 168, height: 220),
            containerBounds: container
        )
        #expect(edge == CGRect(x: 0, y: 0, width: 180, height: 230))
    }

    /// 测试用自定义头像填充色（固定 sRGB 翠绿，避免动态系统色随外观变化）
    private static let customAvatarGreen = NSColor(srgbRed: 0.1, green: 0.85, blue: 0.2, alpha: 1)

    /// 生成纯色位图作为自定义头像图片源
    private static func solidImage(color: NSColor, side: CGFloat = 8) -> NSImage {
        let image = NSImage(size: NSSize(width: side, height: side))
        image.lockFocus()
        color.setFill()
        NSRect(x: 0, y: 0, width: side, height: side).fill()
        image.unlockFocus()
        return image
    }

    /// 把图标画到位图里，判断是否有明显偏红的像素
    private static func hasRedPixel(_ image: NSImage) -> Bool {
        hasPixel(image) { color in
            color.redComponent > 0.6 && color.greenComponent < 0.45
        }
    }

    /// 把图标画到位图里，判断是否有明显的金黄色像素
    private static func hasGoldPixel(_ image: NSImage) -> Bool {
        hasPixel(image) { color in
            color.redComponent > 0.8 && color.greenComponent > 0.45 && color.blueComponent < 0.25
        }
    }

    /// 把图标画到位图里，判断是否存在任意不透明像素
    private static func hasOpaquePixel(_ image: NSImage) -> Bool {
        hasPixel(image) { _ in true }
    }

    /// 按条件扫描图标位图像素
    private static func hasPixel(_ image: NSImage, where matches: (NSColor) -> Bool) -> Bool {
        let side = Int(ceil(max(image.size.width, image.size.height)))
        guard side > 0, let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else { return false }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        NSGraphicsContext.restoreGraphicsState()
        for x in 0..<side {
            for y in 0..<side {
                guard let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), color.alphaComponent > 0.5 else { continue }
                if matches(color) { return true }
            }
        }
        return false
    }
}
#endif
