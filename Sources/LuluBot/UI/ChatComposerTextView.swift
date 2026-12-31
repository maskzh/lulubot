import AppKit
import LuluBotClient
import LuluBotCore
import QuickLookUI
import LuluBotDesign
import SwiftUI

/// 原生 AppKit 富媒体内联输入框（对齐 Apple Messages + Cursor 体验）：
/// - 支持原子化 `InlineTokenAttachment` 微胶囊（一次 Backspace 整块删除、方向键整块跳过、原生 ⌘Z 撤销、悬停看摘要）
/// - 完整尊重中文输入法（IME）组字态 `hasMarkedText()`，选词回车绝不误发送
/// - `Enter` 发送 / 确认 `@` 候选项，`⇧Enter` 插入换行
/// - `⌘C` 自动转为可读 `@标题` 文本；`⌘V` 智能识别图片/文件自动转为内联胶囊
struct ChatComposerTextView: NSViewRepresentable {
    let draft: ComposerDraft
    @Binding var measuredHeight: CGFloat
    let placeholder: String
    let focusRevision: Int
    var isEditable: Bool = true
    let isMentionMenuOpen: Bool
    /// 输入框编辑器代理：供 `@` 面板在光标处精准替换为胶囊
    let mentionEditor: MentionEditorProxy
    let onSegmentsChanged: ([MessageSegment]) -> Void
    /// 编辑器按光标与 IME 组字态实时上报活跃 `@` 查询（nil 表示未处于 `@` 输入态）
    let onMentionQueryChanged: (MentionQuery?) -> Void
    let onSubmit: () -> Void
    /// ⌃↩：立即发送（没有进行中任务时等同普通发送）
    let onSendNow: () -> Void
    let onMentionMoveUp: () -> Void
    let onMentionMoveDown: () -> Void
    let onMentionConfirm: () -> Void
    let onMentionDismiss: () -> Void
    let onPasteMediaFromClipboard: () -> Bool
    let onDropFileURLs: ([URL]) -> Void
    let onFocusChanged: (Bool) -> Void

    /// 最多显示约 7 行，超出后滚动
    private static let maxHeight: CGFloat = DS.Control.composerMaxHeight
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// 遵循 macOS 系统字体大小设置的正文字体
    static var preferredBodyFont: NSFont {
        NSFont.preferredFont(forTextStyle: .body)
    }

    /// 随系统正文字号自适应的单行最小高度（上下留白由外层胶囊统一居中分配，保证单行严格等高 36pt）
    static var preferredMinHeight: CGFloat {
        let font = preferredBodyFont
        let lineHeight = ceil(font.ascender - font.descender + font.leading)
        return max(18, lineHeight)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true

        let textView = ComposerNSTextView()
        textView.delegate = context.coordinator
        textView.coordinator = context.coordinator
        textView.drawsBackground = false
        // 允许内联 NSTextAttachment，但通过自定义 paste 保持纯文本粘贴
        textView.isRichText = true
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.font = Self.preferredBodyFont
        textView.textColor = .labelColor
        textView.insertionPointColor = BrandTheme.nsAccent
        textView.defaultParagraphStyle = Self.defaultParagraphStyle
        textView.typingAttributes = Self.defaultTypingAttributes
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 2
        textView.textContainer?.widthTracksTextView = true
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.placeholderString = placeholder
        textView.isEditable = isEditable
        textView.registerForDraggedTypes([.fileURL, .URL, .png, .tiff])

        scrollView.documentView = textView
        context.coordinator.textView = textView
        context.coordinator.scrollView = scrollView
        context.coordinator.applyDraft(draft)
        mentionEditor.insertHandler = { [weak coordinator = context.coordinator] token in
            coordinator?.insertMentionToken(token) ?? false
        }
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = context.coordinator.textView else { return }
        textView.placeholderString = placeholder
        if textView.isEditable != isEditable {
            textView.isEditable = isEditable
            if !isEditable, textView.window?.firstResponder === textView {
                textView.window?.makeFirstResponder(nil)
            }
        }

        let currentBodyFont = Self.preferredBodyFont
        let fontChanged = context.coordinator.lastDynamicTypeSize != dynamicTypeSize
            || context.coordinator.lastFontPointSize != currentBodyFont.pointSize
        if fontChanged {
            context.coordinator.lastDynamicTypeSize = dynamicTypeSize
            context.coordinator.lastFontPointSize = currentBodyFont.pointSize
            textView.font = currentBodyFont
            textView.defaultParagraphStyle = Self.defaultParagraphStyle
            textView.typingAttributes = Self.defaultTypingAttributes
            context.coordinator.refreshFontAttributes()
            context.coordinator.recalculateHeight()
        }

        // 仅在 AppState 侧发生程序化改写（切 Bot、插胶囊、发完清空、深链预填）时重写编辑器，打字时零重绘零光标跳动
        // 同一 Bot 的草稿在主窗口与独立窗口间共享：不在打字的输入框发现内容落后时同步一次
        let isTyping = textView.window?.isKeyWindow == true && textView.window?.firstResponder === textView
        if context.coordinator.lastAppliedRevision != draft.revision || context.coordinator.lastDraftBotKey != draft.botKey
            || (!isTyping && Self.extractSegments(from: textView.attributedString()) != draft.segments) {
            context.coordinator.applyDraft(draft)
        }

        if context.coordinator.lastFocusRevision != focusRevision {
            context.coordinator.lastFocusRevision = focusRevision
            DispatchQueue.main.async {
                textView.window?.makeFirstResponder(textView)
            }
        }
    }

    /// 使用系统默认段落样式，不设 `minimumLineHeight`：`.SFNS-Regular` 含 leading 而中文回退字体无 leading，
    /// TextKit 1 下设 `minimumLineHeight` 会让纯英文/拼音与含中文行的基线和行高产生 0.69pt 跳变；内联胶囊高度已 ≥ 正文行高
    static var defaultParagraphStyle: NSParagraphStyle {
        .default
    }

    static var defaultTypingAttributes: [NSAttributedString.Key: Any] {
        [
            .font: preferredBodyFont,
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: defaultParagraphStyle
        ]
    }

    static func buildAttributedString(from segments: [MessageSegment]) -> NSAttributedString {
        ComposerAttributedTextCodec.build(from: segments, baseAttributes: defaultTypingAttributes) { token, attrs in
            tokenAttributedString(for: token, attributes: attrs)
        }
    }

    /// 单枚内联胶囊的富文本表示（悬停提示取胶囊详情或标题）
    static func tokenAttributedString(for token: InlineToken, attributes: [NSAttributedString.Key: Any]) -> NSAttributedString {
        let attachment = InlineTokenAttachment(token: token)
        let tokenStr = NSMutableAttributedString(attachment: attachment)
        var tokenAttrs = attributes
        tokenAttrs[.toolTip] = token.detail ?? token.title
        tokenStr.addAttributes(tokenAttrs, range: NSRange(location: 0, length: tokenStr.length))
        return tokenStr
    }

    static func extractSegments(from attributed: NSAttributedString) -> [MessageSegment] {
        ComposerAttributedTextCodec.extractSegments(from: attributed) { ($0 as? InlineTokenAttachment)?.token }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ChatComposerTextView
        weak var textView: ComposerNSTextView?
        weak var scrollView: NSScrollView?
        var lastFocusRevision: Int = -1
        var lastAppliedRevision: Int = -1
        var lastDraftBotKey: String = ""
        var lastDynamicTypeSize: DynamicTypeSize?
        var lastFontPointSize: CGFloat = 0
        private var isApplyingProgrammatically = false

        init(parent: ChatComposerTextView) {
            self.parent = parent
        }

        func applyDraft(_ draft: ComposerDraft) {
            guard let textView, let storage = textView.textStorage else { return }
            lastAppliedRevision = draft.revision
            lastDraftBotKey = draft.botKey

            isApplyingProgrammatically = true
            let built = ChatComposerTextView.buildAttributedString(from: draft.segments)
            storage.setAttributedString(built)
            textView.typingAttributes = ChatComposerTextView.defaultTypingAttributes
            textView.setSelectedRange(NSRange(location: storage.length, length: 0))
            isApplyingProgrammatically = false
            recalculateHeight()
            textView.needsDisplay = true
            // 程序化改写发生在 SwiftUI 更新周期内，延后一帧上报，避免修改状态触发视图更新告警
            DispatchQueue.main.async { [weak self] in
                self?.refreshMentionQuery()
            }
        }

        /// 按光标位置（组字期取组字区末尾）与 IME 组字区重算活跃 `@` 查询并上报
        func refreshMentionQuery() {
            guard let textView else { return }
            let marked = textView.hasMarkedText() ? textView.markedRange() : nil
            let cursor = marked?.upperBound ?? textView.selectedRange().location
            let match = MentionParser.activeQuery(in: textView.string, cursorUTF16Offset: cursor, markedUTF16Range: marked)
            parent.onMentionQueryChanged(match)
        }

        /// 组字状态或取消组字后同步活跃查询
        func mentionStateDidChange() {
            refreshMentionQuery()
        }

        /// 在光标处把活跃 `@query`（含 IME 组字区）替换为胶囊，光标落在胶囊之后
        func insertMentionToken(_ token: InlineToken) -> Bool {
            guard let textView else { return false }
            // 先按组字态算出完整范围（含组字区与分词空格），再结束组字替换，避免 unmark 后空格被误判结束
            let marked = textView.hasMarkedText() ? textView.markedRange() : nil
            let cursor = marked?.upperBound ?? textView.selectedRange().location
            guard let match = MentionParser.activeQuery(in: textView.string, cursorUTF16Offset: cursor, markedUTF16Range: marked) else {
                return false
            }
            if marked != nil {
                textView.unmarkText()
            }
            // 极端输入法可能在 unmarkText 后改变文本长度，替换前校验区间仍在合法范围内
            guard let storage = textView.textStorage,
                  match.utf16Range.location >= 0,
                  NSMaxRange(match.utf16Range) <= storage.length else { return false }
            let replacement = ChatComposerTextView.tokenAttributedString(
                for: token,
                attributes: ChatComposerTextView.defaultTypingAttributes
            )
            textView.typingAttributes = ChatComposerTextView.defaultTypingAttributes
            textView.insertText(replacement, replacementRange: match.utf16Range)
            let insertionEnd = NSRange(location: match.utf16Range.location + replacement.length, length: 0)
            // insertText 已触发 textDidChange 完成片段同步与查询刷新，仅在光标未落到位时补一次
            if textView.selectedRange() != insertionEnd {
                textView.setSelectedRange(insertionEnd)
                refreshMentionQuery()
            }
            return true
        }

        func refreshFontAttributes() {
            guard let textView, let storage = textView.textStorage, !textView.hasMarkedText() else { return }
            let full = NSRange(location: 0, length: storage.length)
            storage.beginEditing()
            storage.addAttributes(ChatComposerTextView.defaultTypingAttributes, range: full)
            storage.endEditing()
            textView.layoutManager?.invalidateLayout(forCharacterRange: full, actualCharacterRange: nil)
            textView.needsDisplay = true
        }

        func textDidChange(_ notification: Notification) {
            guard !isApplyingProgrammatically, let textView else { return }
            textView.typingAttributes = ChatComposerTextView.defaultTypingAttributes
            let segments = ChatComposerTextView.extractSegments(from: textView.attributedString())
            parent.onSegmentsChanged(segments)
            recalculateHeight()
            textView.needsDisplay = true
            refreshMentionQuery()
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard !isApplyingProgrammatically else { return }
            refreshMentionQuery()
        }

        func recalculateHeight() {
            guard let textView, let layoutManager = textView.layoutManager, let container = textView.textContainer else {
                return
            }
            layoutManager.ensureLayout(for: container)
            let minH = ChatComposerTextView.preferredMinHeight
            let used = ceil(layoutManager.usedRect(for: container).height + textView.textContainerInset.height * 2)
            let clamped = min(max(used, minH), ChatComposerTextView.maxHeight)
            scrollView?.hasVerticalScroller = used > ChatComposerTextView.maxHeight
            if abs(parent.measuredHeight - clamped) > 1.5 {
                DispatchQueue.main.async {
                    self.parent.measuredHeight = clamped
                }
            }
        }
    }
}

/// 自定义 NSTextView：拦截 Enter / ⇧Enter / @ 菜单方向键 / ⌘C 可读文本拷贝 / ⌘V 媒体粘贴 / 点击微胶囊调起官方 Quick Look，完整尊重 IME 组字态
final class ComposerNSTextView: NSTextView {
    weak var coordinator: ChatComposerTextView.Coordinator?
    private var pillTrackingArea: NSTrackingArea?
    var placeholderString: String = "" {
        didSet {
            if oldValue != placeholderString { needsDisplay = true }
        }
    }

    /// 禁用 NSTextView 内置的 Quick Look 接管（其默认只认 fileWrapper，会抢走响应链导致 0 项），统一交由 MainChatWindow / FloatingPanel -> QuickLookPresenter 处理
    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        false
    }

    /// 焦点变化回报给 SwiftUI：失焦时收起 `@` 菜单，重新聚焦再弹出
    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            coordinator?.parent.onFocusChanged(true)
            coordinator?.mentionStateDidChange()
        }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { coordinator?.parent.onFocusChanged(false) }
        return resigned
    }

    /// IME 组字（marked text）变化时同步重算高度：拼音换行到第二行时输入框即时增高，不把组字当正式内容
    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        coordinator?.recalculateHeight()
        coordinator?.mentionStateDidChange()
        needsDisplay = true
    }

    /// 结束组字（选词或取消）后同样重算，避免高度停留在组字态
    override func unmarkText() {
        super.unmarkText()
        coordinator?.recalculateHeight()
        coordinator?.mentionStateDidChange()
        needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = pillTrackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        pillTrackingArea = area
    }

    /// 输入框内联微胶囊命中检测的水平容差（pt），避免点在胶囊左右边缘或外留白上落入相邻空格
    private static let tokenHitHorizontalSlop: CGFloat = DS.Spacing.xs
    /// 输入框内联微胶囊命中检测的垂直容差（pt），覆盖单行微偏上/偏下的点击
    private static let tokenHitVerticalSlop: CGFloat = DS.Spacing.xs

    private enum ComposerTokenHit {
        case url(URL, NSRect)
        case textDetail(InlineToken, NSRect)
    }

    private func interactiveToken(at point: NSPoint) -> ComposerTokenHit? {
        guard let layoutManager, let container = textContainer, let storage = textStorage, storage.length > 0 else {
            return nil
        }
        layoutManager.ensureLayout(for: container)
        let origin = textContainerOrigin
        let fullRange = NSRange(location: 0, length: storage.length)

        var bestMatch: (hit: ComposerTokenHit, distanceSquared: CGFloat)?

        // 直接遍历所有内联胶囊附件并基于行矩形外扩命中，避免 glyphIndex(for:) 在胶囊边缘误落入相邻空格导致点空
        storage.enumerateAttribute(.attachment, in: fullRange, options: []) { value, charRange, _ in
            guard let attachment = value as? InlineTokenAttachment else { return }
            let glyphRange = layoutManager.glyphRange(forCharacterRange: charRange, actualCharacterRange: nil)
            guard glyphRange.length > 0, glyphRange.location < layoutManager.numberOfGlyphs else { return }

            var glyphRect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: container)
            let lineRect = layoutManager.lineFragmentRect(forGlyphAt: glyphRange.location, effectiveRange: nil)
            glyphRect.origin.x += origin.x
            glyphRect.origin.y += origin.y
            let minY = min(glyphRect.minY, lineRect.minY + origin.y)
            let maxY = max(glyphRect.maxY, lineRect.maxY + origin.y)
            let expandedRect = NSRect(
                x: glyphRect.minX - Self.tokenHitHorizontalSlop,
                y: minY - Self.tokenHitVerticalSlop,
                width: glyphRect.width + Self.tokenHitHorizontalSlop * 2,
                height: (maxY - minY) + Self.tokenHitVerticalSlop * 2
            )
            guard expandedRect.contains(point) else { return }

            let token = attachment.token
            let candidate: ComposerTokenHit?
            if let url = token.openURL,
               token.kind == .url || FileManager.default.fileExists(atPath: url.path) {
                candidate = .url(url, glyphRect)
            } else if token.previewableDetailText != nil {
                candidate = .textDetail(token, glyphRect)
            } else {
                candidate = nil
            }
            guard let candidate else { return }

            let dx = point.x - glyphRect.midX
            let dy = point.y - glyphRect.midY
            let distSq = dx * dx + dy * dy
            if bestMatch == nil || distSq < bestMatch!.distanceSquared {
                bestMatch = (candidate, distSq)
            }
        }
        return bestMatch?.hit
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if interactiveToken(at: point) != nil {
            NSCursor.pointingHand.set()
            return
        }
        super.mouseMoved(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if event.clickCount == 1, let hit = interactiveToken(at: point) {
            switch hit {
            case .url(let url, let rect):
                let screenRect = window.map { $0.convertToScreen(convert(rect, to: nil)) }
                QuickLookPresenter.shared.preview(url: url, sourceScreenRect: screenRect)
            case .textDetail(let token, _):
                // 窗口级居中 Sheet；关闭后把焦点交回输入框，草稿保持原样
                guard let window else { return }
                MacTextDetailSheet.present(token: token, on: window) { [weak self] in
                    DispatchQueue.main.async {
                        guard let self, let window = self.window else { return }
                        window.makeFirstResponder(self)
                    }
                }
            }
            return
        }
        super.mouseDown(with: event)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if textStorage?.length == 0 && !hasMarkedText() && !placeholderString.isEmpty {
            // 单行尾部截断，超长名称不画到发送按钮下面
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byTruncatingTail
            let resolvedFont = font ?? ChatComposerTextView.preferredBodyFont
            let attrs: [NSAttributedString.Key: Any] = [
                .font: resolvedFont,
                .foregroundColor: NSColor.placeholderTextColor,
                .paragraphStyle: paragraph
            ]
            let inset = textContainerInset
            let pad = textContainer?.lineFragmentPadding ?? 2
            let rect = NSRect(
                x: inset.width + pad,
                y: inset.height,
                width: max(0, bounds.width - (inset.width + pad) * 2),
                height: ceil(resolvedFont.ascender - resolvedFont.descender + resolvedFont.leading)
            )
            (placeholderString as NSString).draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attrs)
        }
    }

    override func writeSelection(to pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        if type == .string {
            let range = selectedRange()
            guard range.length > 0, let storage = textStorage else { return false }
            let slice = storage.attributedSubstring(from: range)
            let plain = ChatComposerTextView.extractSegments(from: slice).plainText
            pboard.setString(plain, forType: .string)
            return true
        }
        return super.writeSelection(to: pboard, type: type)
    }

    override func paste(_ sender: Any?) {
        // 剪贴板包含文件或图片时优先转为内联胶囊；纯文本走无格式粘贴
        let pb = NSPasteboard.general
        let hasFileURL = (pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL])?.isEmpty == false
        let hasImageOnly = !hasFileURL && NSImage(pasteboard: pb) != nil && (pb.string(forType: .string)?.isEmpty ?? true)
        if (hasFileURL || hasImageOnly), coordinator?.parent.onPasteMediaFromClipboard() == true {
            return
        }
        pasteAsPlainText(sender)
    }

    // MARK: - 输入框直接拖入图片、视频、音频与文件

    private func draggedMediaURLs(from pasteboard: NSPasteboard) -> [URL] {
        if let fileURLs = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !fileURLs.isEmpty {
            return fileURLs
        }
        if let image = NSImage(pasteboard: pasteboard),
           let tiff = image.tiffRepresentation,
           let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("dropped-\(UUID().uuidString.prefix(6)).png")
            if (try? png.write(to: tempURL, options: .atomic)) != nil {
                return [tempURL]
            }
        }
        return []
    }

    private func hasSupportedDraggedMedia(_ pasteboard: NSPasteboard) -> Bool {
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            return true
        }
        return NSImage(pasteboard: pasteboard) != nil
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if hasSupportedDraggedMedia(sender.draggingPasteboard) {
            return .copy
        }
        return super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if hasSupportedDraggedMedia(sender.draggingPasteboard) {
            return .copy
        }
        return super.draggingUpdated(sender)
    }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        if hasSupportedDraggedMedia(sender.draggingPasteboard) {
            return true
        }
        return super.prepareForDragOperation(sender)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let urls = draggedMediaURLs(from: sender.draggingPasteboard)
        if !urls.isEmpty {
            coordinator?.parent.onDropFileURLs(urls)
            return true
        }
        return super.performDragOperation(sender)
    }

    override func keyDown(with event: NSEvent) {
        // 输入法正在组字（如拼音候选框打开）时全部交回系统 IME，绝不抢回车或方向键
        if hasMarkedText() {
            super.keyDown(with: event)
            return
        }

        let modifiers = ShortcutModifiers(event.modifierFlags)
        let isMentionOpen = coordinator?.parent.isMentionMenuOpen ?? false

        if isMentionOpen, let nav = KeyboardShortcutMatcher.listNavigation(for: event, acceptTab: true) {
            switch nav {
            case .moveUp:
                coordinator?.parent.onMentionMoveUp()
            case .moveDown:
                coordinator?.parent.onMentionMoveDown()
            case .confirm:
                coordinator?.parent.onMentionConfirm()
            case .cancel:
                coordinator?.parent.onMentionDismiss()
            case .expand, .collapse:
                break
            }
            return
        }

        // 标准终端/Emacs 编辑控制键：⌃J 换行、⌃W 向后删词、⌃U 删至行首
        if let editAction = KeyboardShortcutMatcher.composerEditAction(for: event) {
            switch editAction {
            case .insertNewline:
                insertNewline(nil)
            case .deleteWordBackward:
                deleteWordBackward(nil)
            case .deleteToBeginningOfLine:
                deleteToBeginningOfLine(nil)
            }
            return
        }

        // Return / Keypad Enter：单独按或 ⌘↩ 发送，⌃↩ 立即发送，⇧↩ / ⌥↩ 插入换行
        if event.keyCode == KeyboardShortcutMatcher.KeyCode.returnKey
            || event.keyCode == KeyboardShortcutMatcher.KeyCode.keypadEnter {
            if modifiers == .control {
                coordinator?.parent.onSendNow()
                return
            }
            if modifiers == .shift || modifiers == .option {
                insertNewline(nil)
                return
            }
            if modifiers.isEmpty || modifiers == .command {
                coordinator?.parent.onSubmit()
                return
            }
        }

        super.keyDown(with: event)
    }
}
