#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import LuluBotDesign

@Suite("Mac 窗口级 Sheet 尺寸、遮罩关闭与焦点恢复")
struct MacSheetPresentationTests {
    @Test("小窗口下 Sheet 宽高按父窗口安全边距与比例封顶，大窗口保持理想尺寸")
    func constrainedSizeCapsForSmallParent() {
        let small = MacSheetLayout.constrainedSize(
            idealWidth: DS.Layout.botDetailSheetWidth,
            maxHeight: DS.Layout.formSheetMaxHeight,
            parentSize: CGSize(width: 320, height: 240),
            heightRatio: DS.Layout.sheetHeightRatio
        )
        #expect(small.width == 320 - DS.Layout.sheetParentMargin * 2)
        #expect(small.height == 240 * DS.Layout.sheetHeightRatio)
        #expect(small.width <= 320)
        #expect(small.height <= 240)

        let large = MacSheetLayout.constrainedSize(
            idealWidth: DS.Layout.botDetailSheetWidth,
            maxHeight: DS.Layout.formSheetMaxHeight,
            parentSize: CGSize(width: 920, height: 800),
            heightRatio: DS.Layout.sheetHeightRatio
        )
        #expect(large.width == DS.Layout.botDetailSheetWidth)
        #expect(large.height == DS.Layout.formSheetMaxHeight)
    }

    @Test("窗口过窄时宽度按安全边距收窄，高度不会被比例放大到超出理想上限")
    func constrainedSizeClampsWidthAndHeightSeparately() {
        let narrow = MacSheetLayout.constrainedSize(
            idealWidth: DS.Layout.projectInfoSheetWidth,
            maxHeight: DS.Layout.macDetailSheetMaxHeight,
            parentSize: CGSize(width: 300, height: 900),
            heightRatio: 1
        )
        #expect(narrow.width == 300 - DS.Layout.sheetParentMargin * 2)
        #expect(narrow.height == DS.Layout.macDetailSheetMaxHeight)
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
            width: DS.Layout.botDetailSheetWidth,
            maxHeight: DS.Layout.formSheetMaxHeight,
            heightRatio: DS.Layout.sheetHeightRatio,
            onDismiss: { dismissed = true }
        ) { context in
            Color.clear.frame(width: context.width, height: context.maxHeight)
        }
        await spin()
        let sheet = try #require(parent.attachedSheet)
        let available = MacSheetLayout.constrainedSize(
            idealWidth: DS.Layout.botDetailSheetWidth,
            maxHeight: DS.Layout.formSheetMaxHeight,
            parentSize: MacSheetLayout.parentContentSize(of: parent),
            heightRatio: DS.Layout.sheetHeightRatio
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
}
#endif
