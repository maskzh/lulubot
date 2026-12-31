#if canImport(AppKit)
import AppKit
import LuluBotDesign
import SwiftUI
import Testing

@MainActor
@Suite("详情表单可编辑字段")
struct EditableFormFieldTests {
    @Test("normalizedCommit 拒绝空串与无变化，允许为空时保留空串并去除首尾空白")
    func normalizedCommitPolicy() {
        #expect(InlineEditableField.normalizedCommit("   \n ", current: "LuluBot") == nil)
        #expect(InlineEditableField.normalizedCommit("  LuluBot  ", current: "LuluBot") == nil)
        #expect(InlineEditableField.normalizedCommit("  新项目名 ", current: "LuluBot") == "新项目名")
        #expect(InlineEditableField.normalizedCommit("  ", current: "简介", allowsEmpty: true) == "")
        #expect(InlineEditableField.normalizedCommit("  ", current: "", allowsEmpty: true) == nil)
    }

    @Test("MacOutsideTapPolicy 点外部空白触发失焦，点编辑行或文本框内部不打断编辑")
    func macOutsideTapPolicy() {
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let anchor = NSView(frame: NSRect(x: 160, y: 200, width: 200, height: 28))
        let otherField = NSTextField(frame: NSRect(x: 20, y: 100, width: 120, height: 24))
        content.addSubview(anchor)
        content.addSubview(otherField)

        #expect(MacOutsideTapPolicy.shouldDismiss(pointInContentView: NSPoint(x: 40, y: 260), anchor: anchor, contentView: content))
        #expect(!MacOutsideTapPolicy.shouldDismiss(pointInContentView: NSPoint(x: 200, y: 214), anchor: anchor, contentView: content))
        #expect(!MacOutsideTapPolicy.shouldDismiss(pointInContentView: NSPoint(x: 60, y: 112), anchor: anchor, contentView: content))
    }
}
#endif
