import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI
import UIKit

/// 原生 UIKit 富媒体内联输入框（与 Mac `ChatComposerTextView` 同构）：
/// - 支持原子化 `InlineTokenTextAttachment` 微胶囊（一次退格整块删除、原生撤销恢复、点击预览）
/// - 完整尊重中文输入法（IME）组字态 `markedTextRange != nil`，选词期间绝不覆写内容或丢失候选词
/// - 全程使用 TextKit 2 安全 API（绝不触碰 `layoutManager`）
/// - 复制/剪切输出可读 `@标题` 文本；粘贴智能识别剪贴板图片转为内联胶囊，纯文本自动剥离富文本样式
struct ChatComposerTextView: UIViewRepresentable {
    let draft: ComposerDraft
    @Binding var measuredHeight: CGFloat
    let placeholder: String
    let focusBridge: ChatComposerFocusBridge
    let onSegmentsChanged: ([MessageSegment]) -> Void
    /// 编辑器按光标与 IME 组字态实时上报活跃 `@` 查询（nil 表示未处于 `@` 输入态）
    let onMentionQueryChanged: (MentionQuery?) -> Void
    /// 点按胶囊：回传胶囊与它在输入框可见区域内的矩形（供弹窗锚定胶囊）
    let onTapToken: (InlineToken, CGRect) -> Void
    let onPasteImage: (UIImage) -> Bool
    /// 正在识别语音：期间不可编辑、不响应长按
    var isTranscribing = false
    /// 键盘收起时长按输入框说话的手势事件
    var onVoiceHold: ((VoiceHoldEvent) -> Void)?

    /// 高度回传防抖阈值（pt），避免微小浮点波动引发多余重排
    private static let heightChangeTolerance: CGFloat = 0.5
    /// 测量有效宽度下限（pt），布局宽度就绪前跳过高度计算
    private static let minValidLayoutWidth: CGFloat = 1

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// 当前动态字号下的正文字体
    @MainActor
    static func preferredBodyFont(for traitCollection: UITraitCollection = .current) -> UIFont {
        UIFont.preferredFont(forTextStyle: .body, compatibleWith: traitCollection)
    }

    /// 随系统正文字号自适应的单行最小高度（与胶囊最小高度取大值，保证单行与胶囊齐平）
    @MainActor
    static func preferredMinHeight(for font: UIFont) -> CGFloat {
        max(DS.Control.composerInlinePillMinHeight, ceil(font.ascender - font.descender + font.leading))
    }

    /// 当前动态字号下输入框的垂直内边距（单行严格垂直居中，同时让整个胶囊区域都成为原生点击热区）
    @MainActor
    static func preferredTextContainerInset(for font: UIFont) -> UIEdgeInsets {
        let minLineHeight = preferredMinHeight(for: font)
        let vertical = max(DS.Control.composerButtonInset, (DS.Control.capsuleHeight - minLineHeight) / 2)
        return UIEdgeInsets(top: vertical, left: DS.Control.composerTextInset, bottom: vertical, right: 0)
    }

    /// 输入框整体最小高度（单行与最小边距不超过胶囊高度时严格等于 `DS.Control.capsuleHeight`，避免向上取整撑高胶囊）
    @MainActor
    static func preferredMinTotalHeight(for font: UIFont) -> CGFloat {
        let minContentWithPadding = preferredMinHeight(for: font) + DS.Control.composerButtonInset * 2
        if minContentWithPadding <= DS.Control.capsuleHeight {
            return DS.Control.capsuleHeight
        }
        return ceil(minContentWithPadding)
    }

    /// 当前环境下的输入框整体最小高度
    @MainActor
    static var preferredMinTotalHeight: CGFloat {
        preferredMinTotalHeight(for: preferredBodyFont())
    }

    /// 锁定最小行高，确保行内仅剩胶囊附件时基线与行高完全不抖动
    @MainActor
    static func defaultParagraphStyle(for font: UIFont) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = preferredMinHeight(for: font)
        return style
    }

    @MainActor
    static func defaultTypingAttributes(for font: UIFont) -> [NSAttributedString.Key: Any] {
        [
            .font: font,
            .foregroundColor: UIColor.label,
            .paragraphStyle: defaultParagraphStyle(for: font)
        ]
    }

    @MainActor
    static func buildAttributedString(
        from segments: [MessageSegment],
        bodyFont: UIFont,
        traitCollection: UITraitCollection
    ) -> NSAttributedString {
        ComposerAttributedTextCodec.build(
            from: segments,
            baseAttributes: defaultTypingAttributes(for: bodyFont)
        ) { token, attrs in
            let attachment = InlineTokenTextAttachment(
                token: token,
                bodyFont: bodyFont,
                traitCollection: traitCollection
            )
            let tokenStr = NSMutableAttributedString(attachment: attachment)
            tokenStr.addAttributes(attrs, range: NSRange(location: 0, length: tokenStr.length))
            return tokenStr
        }
    }

    static func extractSegments(from attributed: NSAttributedString) -> [MessageSegment] {
        ComposerAttributedTextCodec.extractSegments(from: attributed) {
            ($0 as? InlineTokenTextAttachment)?.token
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> ComposerUITextView {
        let textView = ComposerUITextView()
        let bodyFont = Self.preferredBodyFont(for: textView.traitCollection)
        textView.coordinator = context.coordinator
        textView.delegate = context.coordinator
        textView.backgroundColor = .clear
        textView.tintColor = BrandTheme.uiAccent
        textView.font = bodyFont
        textView.textColor = .label
        textView.typingAttributes = Self.defaultTypingAttributes(for: bodyFont)
        textView.textContainerInset = Self.preferredTextContainerInset(for: bodyFont)
        textView.textContainer.lineFragmentPadding = DS.Spacing.xxs
        textView.isScrollEnabled = false
        textView.showsHorizontalScrollIndicator = false
        textView.showsVerticalScrollIndicator = false
        textView.adjustsFontForContentSizeCategory = true
        textView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textView.updatePlaceholder(text: placeholder, font: bodyFont)

        context.coordinator.textView = textView
        context.coordinator.lastFocusRevision = focusBridge.focusRevision
        context.coordinator.lastDismissRevision = focusBridge.dismissRevision
        context.coordinator.lastDynamicTypeSize = dynamicTypeSize
        context.coordinator.applyDraft(draft)
        focusBridge.mentionEditor.insertHandler = { [weak coordinator = context.coordinator] token in
            coordinator?.insertMentionToken(token) ?? false
        }
        textView.syncVoiceHoldAvailability()
        return textView
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: ComposerUITextView, context: Context) -> CGSize? {
        let width = proposal.width ?? uiView.bounds.width
        guard width > Self.minValidLayoutWidth else { return nil }
        let height = proposal.height ?? Self.preferredMinTotalHeight(for: Self.preferredBodyFont(for: uiView.traitCollection))
        return CGSize(width: width, height: height)
    }

    func updateUIView(_ textView: ComposerUITextView, context: Context) {
        context.coordinator.parent = self
        if textView.isEditable == isTranscribing {
            textView.isEditable = !isTranscribing
            if isTranscribing, textView.isFirstResponder { textView.resignFirstResponder() }
            textView.syncVoiceHoldAvailability()
        }
        let bodyFont = Self.preferredBodyFont(for: textView.traitCollection)
        textView.updatePlaceholder(text: placeholder, font: bodyFont)

        if context.coordinator.lastDynamicTypeSize != dynamicTypeSize {
            context.coordinator.lastDynamicTypeSize = dynamicTypeSize
            context.coordinator.refreshAppearance()
        }

        // 程序化改写（切会话、插胶囊、发完清空、分享预填）时重写编辑器；打字期间绝不覆写
        let revisionChanged = context.coordinator.lastAppliedRevision != draft.revision
            || context.coordinator.lastDraftBotKey != draft.botKey
        let hasMarkedText = textView.markedTextRange != nil
        if revisionChanged {
            context.coordinator.applyDraft(draft)
        } else if !hasMarkedText, !textView.isFirstResponder,
                  Self.extractSegments(from: textView.attributedText) != draft.segments {
            context.coordinator.applyDraft(draft)
        }

        if context.coordinator.lastFocusRevision != focusBridge.focusRevision {
            context.coordinator.lastFocusRevision = focusBridge.focusRevision
            if !textView.isFirstResponder {
                DispatchQueue.main.async {
                    textView.becomeFirstResponder()
                }
            }
        }
        if context.coordinator.lastDismissRevision != focusBridge.dismissRevision {
            context.coordinator.lastDismissRevision = focusBridge.dismissRevision
            if textView.isFirstResponder {
                DispatchQueue.main.async {
                    textView.resignFirstResponder()
                }
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: ChatComposerTextView
        weak var textView: ComposerUITextView?
        var lastAppliedRevision: Int = -1
        var lastDraftBotKey: String = ""
        var lastFocusRevision: UInt64 = 0
        var lastDismissRevision: UInt64 = 0
        var lastDynamicTypeSize: DynamicTypeSize?
        private var isApplyingProgrammatically = false

        init(parent: ChatComposerTextView) {
            self.parent = parent
        }

        func applyDraft(_ draft: ComposerDraft) {
            guard let textView else { return }
            lastAppliedRevision = draft.revision
            lastDraftBotKey = draft.botKey

            isApplyingProgrammatically = true
            defer { isApplyingProgrammatically = false }

            // 程序化插入胶囊或改写前先结束 IME 组字，避免残留未确认下划线
            if textView.markedTextRange != nil {
                textView.unmarkText()
            }

            let bodyFont = ChatComposerTextView.preferredBodyFont(for: textView.traitCollection)
            let built = ChatComposerTextView.buildAttributedString(
                from: draft.segments,
                bodyFont: bodyFont,
                traitCollection: textView.traitCollection
            )
            textView.textStorage.setAttributedString(built)
            textView.typingAttributes = ChatComposerTextView.defaultTypingAttributes(for: bodyFont)
            textView.selectedRange = NSRange(location: textView.textStorage.length, length: 0)
            textView.syncPlaceholderVisibility()
            recalculateHeight()
            // 程序化改写发生在 SwiftUI 更新周期内，延后一帧上报，避免修改状态触发视图更新告警
            DispatchQueue.main.async { [weak self] in
                self?.refreshMentionQuery()
            }
        }

        /// 按光标位置（组字期取组字区末尾）与 IME 组字区重算活跃 `@` 查询并上报
        func refreshMentionQuery() {
            guard let textView else { return }
            let marked = markedUTF16Range(of: textView)
            let cursor = marked.map { NSMaxRange($0) } ?? textView.selectedRange.location
            let match = MentionParser.activeQuery(in: textView.text, cursorUTF16Offset: cursor, markedUTF16Range: marked)
            parent.onMentionQueryChanged(match)
        }

        /// 组字状态或取消组字后同步活跃查询
        func mentionStateDidChange() {
            refreshMentionQuery()
        }

        /// 取输入框当前 IME 组字区的 UTF-16 范围（无组字返回 nil）
        private func markedUTF16Range(of textView: UITextView) -> NSRange? {
            guard let marked = textView.markedTextRange else { return nil }
            let start = textView.offset(from: textView.beginningOfDocument, to: marked.start)
            let end = textView.offset(from: textView.beginningOfDocument, to: marked.end)
            guard end > start else { return nil }
            return NSRange(location: start, length: end - start)
        }

        /// 在光标处把活跃 `@query`（含 IME 组字区）替换为胶囊，光标落在胶囊之后
        func insertMentionToken(_ token: InlineToken) -> Bool {
            guard let textView else { return false }
            // 先按组字态算出完整范围（含组字区与分词空格），再结束组字替换，避免 unmark 后空格被误判结束
            let marked = markedUTF16Range(of: textView)
            let cursor = marked.map { NSMaxRange($0) } ?? textView.selectedRange.location
            guard let match = MentionParser.activeQuery(in: textView.text, cursorUTF16Offset: cursor, markedUTF16Range: marked) else {
                return false
            }
            if marked != nil {
                textView.unmarkText()
            }
            // 极端输入法可能在 unmarkText 后改变文本长度，替换前校验区间仍在合法范围内
            guard match.utf16Range.location >= 0,
                  NSMaxRange(match.utf16Range) <= textView.textStorage.length else { return false }
            let bodyFont = ChatComposerTextView.preferredBodyFont(for: textView.traitCollection)
            let attachment = InlineTokenTextAttachment(
                token: token,
                bodyFont: bodyFont,
                traitCollection: textView.traitCollection
            )
            let replacement = NSMutableAttributedString(attachment: attachment)
            replacement.addAttributes(
                ChatComposerTextView.defaultTypingAttributes(for: bodyFont),
                range: NSRange(location: 0, length: replacement.length)
            )
            textView.typingAttributes = ChatComposerTextView.defaultTypingAttributes(for: bodyFont)
            textView.textStorage.replaceCharacters(in: match.utf16Range, with: replacement)
            textView.selectedRange = NSRange(location: match.utf16Range.location + replacement.length, length: 0)
            textView.syncPlaceholderVisibility()
            let segments = ChatComposerTextView.extractSegments(from: textView.attributedText)
            parent.onSegmentsChanged(segments)
            recalculateHeight()
            refreshMentionQuery()
            return true
        }

        /// 外观（浅/深色）或 Dynamic Type 变化时重绘全部内联微胶囊并刷新行高
        func refreshAppearance() {
            guard let textView else { return }
            let bodyFont = ChatComposerTextView.preferredBodyFont(for: textView.traitCollection)
            let typingAttrs = ChatComposerTextView.defaultTypingAttributes(for: bodyFont)

            textView.font = bodyFont
            textView.textContainerInset = ChatComposerTextView.preferredTextContainerInset(for: bodyFont)
            textView.updatePlaceholder(text: parent.placeholder, font: bodyFont)

            let storage = textView.textStorage
            let fullRange = NSRange(location: 0, length: storage.length)
            if fullRange.length > 0 {
                storage.beginEditing()
                storage.enumerateAttribute(.attachment, in: fullRange, options: []) { value, _, _ in
                    if let attachment = value as? InlineTokenTextAttachment {
                        attachment.updateAppearance(bodyFont: bodyFont, traitCollection: textView.traitCollection)
                    }
                }
                // 组字期间不覆盖全文属性以免打断 IME 下划线
                if textView.markedTextRange == nil {
                    storage.addAttributes(typingAttrs, range: fullRange)
                }
                storage.endEditing()
            }
            if textView.markedTextRange == nil {
                textView.typingAttributes = typingAttrs
            }
            if let textLayoutManager = textView.textLayoutManager {
                textLayoutManager.invalidateLayout(for: textLayoutManager.documentRange)
            }
            textView.syncPlaceholderVisibility()
            recalculateHeight()
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            if !parent.focusBridge.isFocused {
                parent.focusBridge.isFocused = true
            }
            refreshMentionQuery()
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            if parent.focusBridge.isFocused {
                parent.focusBridge.isFocused = false
            }
        }

        func textViewDidChange(_ textView: UITextView) {
            guard !isApplyingProgrammatically, let composerView = textView as? ComposerUITextView else { return }
            if composerView.markedTextRange == nil {
                let bodyFont = ChatComposerTextView.preferredBodyFont(for: composerView.traitCollection)
                composerView.typingAttributes = ChatComposerTextView.defaultTypingAttributes(for: bodyFont)
            }
            composerView.syncPlaceholderVisibility()
            let segments = ChatComposerTextView.extractSegments(from: composerView.attributedText)
            parent.onSegmentsChanged(segments)
            recalculateHeight()
            refreshMentionQuery()
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            guard !isApplyingProgrammatically else { return }
            refreshMentionQuery()
        }

        func recalculateHeight() {
            guard let textView else { return }
            let availableWidth = textView.bounds.width
            guard availableWidth > ChatComposerTextView.minValidLayoutWidth else { return }

            let bodyFont = ChatComposerTextView.preferredBodyFont(for: textView.traitCollection)
            let minH = ChatComposerTextView.preferredMinTotalHeight(for: bodyFont)
            let maxH = max(minH, DS.Control.composerMaxHeight)
            let currentInset = textView.textContainerInset
            let fitting = textView.sizeThatFits(CGSize(width: availableWidth, height: .greatestFiniteMagnitude)).height
            let contentHeight = max(0, fitting - currentInset.top - currentInset.bottom)

            let minVerticalInset = DS.Control.composerButtonInset
            let fitsSingleCapsule = contentHeight + minVerticalInset * 2 <= DS.Control.capsuleHeight
            let targetVertical = fitsSingleCapsule
                ? (DS.Control.capsuleHeight - contentHeight) / 2
                : minVerticalInset

            if abs(currentInset.top - targetVertical) > ChatComposerTextView.heightChangeTolerance
                || abs(currentInset.bottom - targetVertical) > ChatComposerTextView.heightChangeTolerance {
                textView.textContainerInset = UIEdgeInsets(
                    top: targetVertical,
                    left: currentInset.left,
                    bottom: targetVertical,
                    right: currentInset.right
                )
            }

            let targetHeight: CGFloat = fitsSingleCapsule
                ? DS.Control.capsuleHeight
                : ceil(contentHeight + targetVertical * 2)
            let clamped = min(max(targetHeight, minH), maxH)
            let shouldScroll = targetHeight > maxH

            if textView.isScrollEnabled != shouldScroll {
                textView.isScrollEnabled = shouldScroll
            }
            textView.showsVerticalScrollIndicator = shouldScroll
            if shouldScroll {
                textView.scrollRangeToVisible(textView.selectedRange)
            }

            if abs(parent.measuredHeight - clamped) > ChatComposerTextView.heightChangeTolerance {
                DispatchQueue.main.async {
                    self.parent.measuredHeight = clamped
                }
            }
        }
    }
}

/// 自定义 UITextView：TextKit 2 安全内联胶囊命中检测、IME 组字保护、可读复制/剪切与图片粘贴
@MainActor
final class ComposerUITextView: UITextView, UIGestureRecognizerDelegate {
    /// 点击微胶囊命中检测的水平/垂直外扩容差（pt）
    private static let tokenHitSlop: CGFloat = DS.Spacing.sm
    /// 在 `closestPosition(to:)` 前后探测的字符偏移窗口
    private static let tokenProbeOffsets = [-1, 0, 1]

    weak var coordinator: ChatComposerTextView.Coordinator?

    private let placeholderLabel: UILabel = {
        let label = UILabel()
        label.isUserInteractionEnabled = false
        label.numberOfLines = 1
        label.lineBreakMode = .byTruncatingTail
        label.backgroundColor = .clear
        return label
    }()

    private lazy var tokenTapRecognizer: UITapGestureRecognizer = {
        let recognizer = UITapGestureRecognizer(target: self, action: #selector(handleTokenTap(_:)))
        recognizer.delegate = self
        recognizer.cancelsTouchesInView = false
        return recognizer
    }()

    /// 长按说话：只在键盘收起时启用，编辑态保留系统原生的选字、放大镜与粘贴
    lazy var voiceHoldRecognizer: UILongPressGestureRecognizer = {
        let recognizer = UILongPressGestureRecognizer(target: self, action: #selector(handleVoiceHold(_:)))
        recognizer.minimumPressDuration = VoiceHold.pressDuration
        recognizer.delegate = self
        return recognizer
    }()

    private var lastMeasuredWidth: CGFloat = 0
    private var placeholderText: String = ""
    private var placeholderFont: UIFont = UIFont.preferredFont(forTextStyle: .body)

    override init(frame: CGRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        addSubview(placeholderLabel)
        addGestureRecognizer(tokenTapRecognizer)
        addGestureRecognizer(voiceHoldRecognizer)
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitPreferredContentSizeCategory.self]) { (self: Self, _) in
            self.coordinator?.refreshAppearance()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func updatePlaceholder(text: String, font: UIFont) {
        guard placeholderText != text || placeholderFont.pointSize != font.pointSize else { return }
        placeholderText = text
        placeholderFont = font
        placeholderLabel.attributedText = NSAttributedString(
            string: text,
            attributes: [
                .font: font,
                .foregroundColor: UIColor.placeholderText,
                .paragraphStyle: ChatComposerTextView.defaultParagraphStyle(for: font)
            ]
        )
        syncPlaceholderVisibility()
        setNeedsLayout()
    }

    func syncPlaceholderVisibility() {
        placeholderLabel.isHidden = textStorage.length > 0 || markedTextRange != nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let x = textContainerInset.left + textContainer.lineFragmentPadding
        let y = textContainerInset.top
        let width = max(0, bounds.width - x - textContainerInset.right - textContainer.lineFragmentPadding)
        let minHeight = ChatComposerTextView.preferredMinHeight(for: placeholderFont)
        let fittingHeight = placeholderLabel.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        placeholderLabel.frame = CGRect(x: x, y: y, width: width, height: max(minHeight, ceil(fittingHeight)))

        if abs(bounds.width - lastMeasuredWidth) > 0.5 {
            lastMeasuredWidth = bounds.width
            coordinator?.recalculateHeight()
        }
    }

    override func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
        super.setMarkedText(markedText, selectedRange: selectedRange)
        syncPlaceholderVisibility()
        coordinator?.recalculateHeight()
        coordinator?.mentionStateDidChange()
    }

    override func unmarkText() {
        super.unmarkText()
        syncPlaceholderVisibility()
        coordinator?.recalculateHeight()
        coordinator?.mentionStateDidChange()
    }

    // MARK: - 长按说话

    @discardableResult
    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        syncVoiceHoldAvailability()
        return became
    }

    @discardableResult
    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        syncVoiceHoldAvailability()
        return resigned
    }

    // MARK: - 点击内联微胶囊预览（TextKit 2 安全 UITextInput 坐标查询）

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if gestureRecognizer === tokenTapRecognizer {
            // 非胶囊区域直接拒收触摸，避免与 UITextView 内部聚焦/光标手势竞争导致无法弹起键盘
            let point = touch.location(in: self)
            return interactiveToken(at: point) != nil
        }
        return true
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === tokenTapRecognizer {
            let point = gestureRecognizer.location(in: self)
            return interactiveToken(at: point) != nil
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }

    @objc
    private func handleTokenTap(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended else { return }
        let point = recognizer.location(in: self)
        if let hit = interactiveToken(at: point) {
            // firstRect 在内容坐标系，减去滚动偏移换成视图可见区域坐标，与 SwiftUI 外框一致
            coordinator?.parent.onTapToken(hit.token, hit.rect.offsetBy(dx: -bounds.minX, dy: -bounds.minY))
        }
    }

    /// 仅通过 `UITextInput`（`closestPosition(to:)` + `firstRect(for:)`）检测胶囊命中，绝不触碰 `layoutManager`
    private func interactiveToken(at point: CGPoint) -> (token: InlineToken, rect: CGRect)? {
        let totalLength = textStorage.length
        guard totalLength > 0, let nearest = closestPosition(to: point) else { return nil }
        let baseOffset = offset(from: beginningOfDocument, to: nearest)

        var bestMatch: (token: InlineToken, rect: CGRect, distanceSquared: CGFloat)?
        for delta in Self.tokenProbeOffsets {
            let index = baseOffset + delta
            guard index >= 0, index < totalLength else { continue }
            guard let attachment = textStorage.attribute(.attachment, at: index, effectiveRange: nil) as? InlineTokenTextAttachment else {
                continue
            }
            let token = attachment.token
            guard token.openURL != nil || token.previewableDetailText != nil else { continue }
            guard let start = position(from: beginningOfDocument, offset: index),
                  let end = position(from: start, offset: 1),
                  let range = textRange(from: start, to: end) else {
                continue
            }
            let rect = firstRect(for: range)
            guard !rect.isNull, !rect.isInfinite, rect.width > 0, rect.height > 0 else { continue }

            let expanded = rect.insetBy(dx: -Self.tokenHitSlop, dy: -Self.tokenHitSlop)
            guard expanded.contains(point) else { continue }

            let dx = point.x - rect.midX
            let dy = point.y - rect.midY
            let distSq = dx * dx + dy * dy
            if bestMatch == nil || distSq < bestMatch!.distanceSquared {
                bestMatch = (token, rect, distSq)
            }
        }
        return bestMatch.map { ($0.token, $0.rect) }
    }

    // MARK: - 复制 / 剪切 / 粘贴

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)) {
            return UIPasteboard.general.hasImages || UIPasteboard.general.hasStrings
        }
        return super.canPerformAction(action, withSender: sender)
    }

    override func copy(_ sender: Any?) {
        let range = selectedRange
        guard range.length > 0, range.upperBound <= textStorage.length else { return }
        let slice = textStorage.attributedSubstring(from: range)
        UIPasteboard.general.string = ChatComposerTextView.extractSegments(from: slice).plainText
    }

    override func cut(_ sender: Any?) {
        let range = selectedRange
        guard range.length > 0, range.upperBound <= textStorage.length else { return }
        let slice = textStorage.attributedSubstring(from: range)
        UIPasteboard.general.string = ChatComposerTextView.extractSegments(from: slice).plainText
        if let selectedTextRange {
            replace(selectedTextRange, withText: "")
        }
    }

    override func paste(_ sender: Any?) {
        let pasteboard = UIPasteboard.general
        let hasPlainText = !(pasteboard.string?.isEmpty ?? true)
        if pasteboard.hasImages, !hasPlainText, let image = pasteboard.image,
           coordinator?.parent.onPasteImage(image) == true {
            return
        }
        if let plain = pasteboard.string {
            insertText(plain)
        }
    }
}
