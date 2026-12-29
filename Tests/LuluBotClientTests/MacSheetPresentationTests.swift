#if os(macOS)
import AppKit
import Combine
import SwiftUI
import Testing
@testable import LuluBot
@testable import LuluBotDesign

@MainActor
private final class MacSheetToggleModel: ObservableObject {
    @Published var isPresented = false
}

private final class MacSheetSizeRecorder {
    var sizes: [CGSize] = []
    var lastSize: CGSize? { sizes.last }

    func record(_ size: CGSize) {
        sizes.append(size)
    }
}

private struct MacSheetNativeHarness: View {
    @ObservedObject var model: MacSheetToggleModel
    let sizing: MacSheetSizing
    let recorder: MacSheetSizeRecorder

    var body: some View {
        Color.clear
            .macSheet(isPresented: $model.isPresented, sizing: sizing) { size in
                let _ = recorder.record(size)
                Color.clear.frame(width: size.width, height: size.height)
            }
    }
}

@Suite("Mac 窗口级 Sheet 尺寸、遮罩关闭与焦点恢复")
struct MacSheetPresentationTests {
    @Test("三档 Sheet 尺寸随父窗口等比伸缩、夹在上下限并受安全边距封顶，零尺寸回退最小宽高")
    func responsiveSizeForPresets() {
        let cases: [(MacSheetSizing, CGSize, CGSize)] = [
            (.detail, CGSize(width: 440, height: 400), CGSize(width: 408, height: 360)),
            (.detail, CGSize(width: 920, height: 640), CGSize(width: 588, height: 524)),
            (.detail, CGSize(width: 1200, height: 800), CGSize(width: 720, height: 656)),
            (.detail, CGSize(width: 1440, height: 960), CGSize(width: 720, height: 780)),
            (.form, CGSize(width: 440, height: 400), CGSize(width: 408, height: 368)),
            (.form, CGSize(width: 920, height: 640), CGSize(width: 533, height: 524)),
            (.form, CGSize(width: 1200, height: 800), CGSize(width: 640, height: 656)),
            (.form, CGSize(width: 1440, height: 960), CGSize(width: 640, height: 780))
        ]
        for (sizing, parent, expected) in cases {
            #expect(MacSheetLayout.size(for: sizing, parentSize: parent) == expected)
        }
        // 紧凑档宽度在 920 宽下按 0.48 取 441，大窗口封顶 520
        #expect(MacSheetLayout.size(for: .compact, parentSize: CGSize(width: 440, height: 400)) == CGSize(width: 408, height: 328))
        #expect(MacSheetLayout.size(for: .compact, parentSize: CGSize(width: 920, height: 640)) == CGSize(width: 441, height: 524))
        #expect(MacSheetLayout.size(for: .compact, parentSize: CGSize(width: 1200, height: 800)) == CGSize(width: 520, height: 656))
        #expect(MacSheetLayout.size(for: .compact, parentSize: CGSize(width: 1440, height: 960)) == CGSize(width: 520, height: 780))

        // 零尺寸回退各档最小宽高
        #expect(MacSheetLayout.size(for: .detail, parentSize: .zero) == CGSize(width: DS.Layout.detailSheetMinWidth, height: DS.Layout.detailSheetMinHeight))
        #expect(MacSheetLayout.size(for: .form, parentSize: .zero) == CGSize(width: DS.Layout.formSheetMinWidth, height: DS.Layout.formSheetMinHeight))
        #expect(MacSheetLayout.size(for: .compact, parentSize: .zero) == CGSize(width: DS.Layout.compactSheetMinWidth, height: DS.Layout.compactSheetMinHeight))

        // 极小父窗口安全边距封顶后兜底至少 1pt
        let tiny = MacSheetLayout.size(for: .detail, parentSize: CGSize(width: 20, height: 20))
        #expect(tiny == CGSize(width: 1, height: 1))
    }

    @MainActor
    @Test("Sheet 呈现、遮罩关闭判定、嵌套子 Sheet 防误关、小窗口封顶与焦点恢复")
    func presenterLifecycleBackdropPolicyAndFocusRestore() async throws {
        _ = NSApplication.shared
        func spin() async {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(5))
        }
        func makeWindow(size: CGSize) -> NSWindow {
            let window = NSWindow(
                contentRect: NSRect(origin: .zero, size: size),
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            window.contentView = NSView(frame: NSRect(origin: .zero, size: size))
            return window
        }
        func mouseEvent(in window: NSWindow, at point: CGPoint) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: point,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 0,
                clickCount: 1,
                pressure: 1
            ))
        }

        let parent = makeWindow(size: CGSize(width: 320, height: 240))
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        textView.string = "输入框草稿"
        parent.contentView = textView
        parent.makeKeyAndOrderFront(nil)
        await Task.yield()
        parent.makeFirstResponder(textView)
        defer { parent.orderOut(nil) }

        // 1. 小窗口呈现 Sheet 时按父窗口封顶
        var dismissed = false
        let presenter = MacSheetPresenter.present(
            on: parent,
            sizing: .form,
            onDismiss: { dismissed = true }
        ) { context in
            Color.clear.frame(width: context.width, height: context.maxHeight)
        }
        await spin()
        let sheet = try #require(parent.attachedSheet)
        let available = MacSheetLayout.size(
            for: .form,
            parentSize: MacSheetLayout.parentContentSize(of: parent)
        )
        #expect(sheet.sheetParent === parent)
        #expect(sheet.isVisible)
        #expect(sheet.frame.width <= available.width + 1)
        #expect(sheet.frame.height <= available.height + 1)
        #expect(sheet.frame.width <= MacSheetLayout.parentContentSize(of: parent).width)
        #expect(sheet.frame.height <= MacSheetLayout.parentContentSize(of: parent).height)

        // 2. 点击父窗口 Sheet 外区域才关闭；Sheet 内、其他窗口与嵌套子 Sheet 均不误关
        let outsideScreen = CGPoint(x: sheet.frame.minX - 20, y: sheet.frame.midY)
        let outsideInParent = parent.convertFromScreen(NSRect(origin: outsideScreen, size: .zero)).origin
        #expect(MacSheetBackdropDismissMonitor.shouldDismiss(
            event: try mouseEvent(in: parent, at: outsideInParent),
            sheetWindow: sheet
        ))
        let insideScreen = CGPoint(x: sheet.frame.midX, y: sheet.frame.midY)
        let insideInParent = parent.convertFromScreen(NSRect(origin: insideScreen, size: .zero)).origin
        #expect(!MacSheetBackdropDismissMonitor.shouldDismiss(
            event: try mouseEvent(in: parent, at: insideInParent),
            sheetWindow: sheet
        ))
        #expect(!MacSheetBackdropDismissMonitor.shouldDismiss(
            event: try mouseEvent(in: sheet, at: CGPoint(x: 20, y: 20)),
            sheetWindow: sheet
        ))
        let other = makeWindow(size: CGSize(width: 240, height: 240))
        other.orderFront(nil)
        defer { other.orderOut(nil) }
        #expect(!MacSheetBackdropDismissMonitor.shouldDismiss(
            event: try mouseEvent(in: other, at: CGPoint(x: 20, y: 20)),
            sheetWindow: sheet
        ))
        let nested = makeWindow(size: CGSize(width: 240, height: 120))
        sheet.beginSheet(nested) { _ in }
        await spin()
        #expect(sheet.attachedSheet === nested)
        #expect(!MacSheetBackdropDismissMonitor.shouldDismiss(
            event: try mouseEvent(in: parent, at: outsideInParent),
            sheetWindow: sheet
        ))
        sheet.endSheet(nested)
        await spin()
        #expect(sheet.attachedSheet == nil)

        // 3. 关闭后恢复第一响应者且草稿不变
        await Task.yield()
        presenter.dismiss()
        await spin()
        #expect(parent.attachedSheet == nil)
        #expect(dismissed)
        #expect(parent.firstResponder === textView)
        #expect(textView.string == "输入框草稿")

    }

    @MainActor
    @Test("Sheet 呈现期间随父窗口放大与缩小实时跟随，短内容保持自然紧凑高度")
    func presenterFollowsParentWindowResize() async throws {
        _ = NSApplication.shared
        func spin() async {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(10))
        }
        let initial = CGSize(width: 440, height: 400)
        let parent = NSWindow(
            contentRect: NSRect(origin: .zero, size: initial),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        parent.contentView = NSView(frame: NSRect(origin: .zero, size: initial))
        parent.makeKeyAndOrderFront(nil)
        defer { parent.orderOut(nil) }
        await spin()

        // 短内容：宽度跟随上下文伸缩，高度保持 120pt 自然紧凑
        let presenter = MacSheetPresenter.present(on: parent, sizing: .form) { context in
            Color.clear.frame(width: context.width, height: 120)
        }
        await spin()
        let sheet = try #require(parent.attachedSheet)
        func sheetSize() -> CGSize {
            sheet.contentView?.bounds.size ?? .zero
        }
        func expectedLayout() -> CGSize {
            MacSheetLayout.size(for: .form, parentSize: MacSheetLayout.parentContentSize(of: parent))
        }

        // 1. 440×400 小窗口：宽度受安全边距封顶
        #expect(MacSheetLayout.parentContentSize(of: parent) == initial)
        let small = expectedLayout()
        #expect(small == CGSize(width: 408, height: 368))
        #expect(abs(sheetSize().width - small.width) < 1)
        #expect(abs(sheetSize().height - 120) < 0.5)

        // 2. 放大到 1200×800：Sheet 宽度同步放大，短内容高度不变
        parent.setContentSize(CGSize(width: 1200, height: 800))
        await spin()
        let large = expectedLayout()
        #expect(MacSheetLayout.parentContentSize(of: parent) == CGSize(width: 1200, height: 800))
        #expect(large == CGSize(width: 640, height: 656))
        #expect(abs(sheetSize().width - large.width) < 1)
        #expect(abs(sheetSize().height - 120) < 0.5)

        // 3. 缩回到 500×420：Sheet 宽度同步缩小，仍受档位下限约束
        parent.setContentSize(CGSize(width: 500, height: 420))
        await spin()
        let medium = expectedLayout()
        #expect(MacSheetLayout.parentContentSize(of: parent) == CGSize(width: 500, height: 420))
        #expect(medium == CGSize(width: 460, height: 388))
        #expect(abs(sheetSize().width - medium.width) < 1)
        #expect(abs(sheetSize().height - 120) < 0.5)

        presenter.dismiss()
        await spin()
        #expect(parent.attachedSheet == nil)
    }

    @MainActor
    @Test("触发视图挂载后先缩放父窗口再打开 Sheet，以及打开期间再次缩放，尺寸始终与当前父窗口一致")
    func nativeMacSheetTracksParentSizeOnOpenAndResize() async throws {
        _ = NSApplication.shared
        func spin() async {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(15))
        }
        func waitUntil(_ condition: @MainActor () -> Bool, timeout: TimeInterval = 3) async -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if condition() { return true }
                await spin()
            }
            return condition()
        }

        let model = MacSheetToggleModel()
        let recorder = MacSheetSizeRecorder()
        let initial = CGSize(width: 1280, height: 840)
        let parent = NSWindow(
            contentRect: NSRect(origin: .zero, size: initial),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        let hosting = NSHostingView(rootView: MacSheetNativeHarness(model: model, sizing: .form, recorder: recorder))
        hosting.frame = NSRect(origin: .zero, size: initial)
        parent.contentView = hosting
        parent.makeKeyAndOrderFront(nil)
        defer { parent.orderOut(nil) }
        await spin()

        // 1. 打开前把父窗口从 1280×840 缩到 920×640，首次打开必须直接拿到最新尺寸
        parent.setContentSize(CGSize(width: 920, height: 640))
        await spin()
        model.isPresented = true
        let firstExpected = MacSheetLayout.size(for: .form, parentSize: CGSize(width: 920, height: 640))
        let opened = await waitUntil {
            parent.attachedSheet != nil && recorder.lastSize == firstExpected
        }
        #expect(opened)
        #expect(recorder.lastSize == firstExpected)
        let sheet = try #require(parent.attachedSheet)
        #expect(abs((sheet.contentView?.bounds.width ?? 0) - firstExpected.width) < 1)
        #expect(abs((sheet.contentView?.bounds.height ?? 0) - firstExpected.height) < 1)

        // 2. Sheet 打开期间放大父窗口，Sheet 尺寸实时跟随
        parent.setContentSize(CGSize(width: 1200, height: 800))
        let secondExpected = MacSheetLayout.size(for: .form, parentSize: CGSize(width: 1200, height: 800))
        let enlarged = await waitUntil { recorder.lastSize == secondExpected }
        #expect(enlarged)
        #expect(abs((sheet.contentView?.bounds.width ?? 0) - secondExpected.width) < 1)
        #expect(abs((sheet.contentView?.bounds.height ?? 0) - secondExpected.height) < 1)

        // 3. Sheet 打开期间缩回，尺寸同步缩小
        parent.setContentSize(CGSize(width: 500, height: 420))
        let thirdExpected = MacSheetLayout.size(for: .form, parentSize: CGSize(width: 500, height: 420))
        let shrunk = await waitUntil { recorder.lastSize == thirdExpected }
        #expect(shrunk)
        #expect(abs((sheet.contentView?.bounds.width ?? 0) - thirdExpected.width) < 1)
        #expect(abs((sheet.contentView?.bounds.height ?? 0) - thirdExpected.height) < 1)

        model.isPresented = false
        let closed = await waitUntil { parent.attachedSheet == nil }
        #expect(closed)
    }

    @MainActor
    @Test("LuluBotApplication 拦截 requestUserAttention，避免非激活态 Sheet 触发程序坞跳动")
    func applicationSuppressesUserAttentionRequest() throws {
        let selector = #selector(NSApplication.requestUserAttention(_:))
        let subclassMethod = try #require(class_getInstanceMethod(LuluBotApplication.self, selector))
        let baseMethod = try #require(class_getInstanceMethod(NSApplication.self, selector))
        #expect(method_getImplementation(subclassMethod) != method_getImplementation(baseMethod))
        // swift test 进程内 NSApplication 单例无法重建，直接用覆写后的 IMP 调用已有单例（覆写实现不访问实例状态）
        typealias RequestUserAttentionIMP = @convention(c) (AnyObject, Selector, UInt) -> Int
        let imp = unsafeBitCast(method_getImplementation(subclassMethod), to: RequestUserAttentionIMP.self)
        let app = NSApplication.shared
        #expect(imp(app, selector, NSApplication.RequestUserAttentionType.criticalRequest.rawValue) == 0)
        #expect(imp(app, selector, NSApplication.RequestUserAttentionType.informationalRequest.rawValue) == 0)
    }

    @Test("AppBundle Info.plist 的 NSPrincipalClass 指向 LuluBotApplication")
    func infoPlistPrincipalClass() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let data = try Data(contentsOf: repoRoot.appendingPathComponent("AppBundle/Info.plist"))
        let plist = try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        #expect(plist["NSPrincipalClass"] as? String == "LuluBotApplication")
    }
}
#endif
