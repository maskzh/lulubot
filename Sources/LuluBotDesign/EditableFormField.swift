import LuluBotCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// 详情表单统一的内联可编辑文本控件（Mac 与 iOS、Bot 详情与项目详情唯一实现）：
/// 统一持有草稿、编辑态、失焦 / 点空白区 / 回车 / 关窗自动提交、Esc 撤销、空值回退与失败回滚。
public struct InlineEditableField: View {
    let label: String
    let placeholder: String
    let value: String
    let allowsEmpty: Bool
    let lineLimit: ClosedRange<Int>
    let alignment: TextAlignment
    let font: Font
    let outsetsTextField: Bool
    let onCommit: @MainActor (String) async -> Bool

    @State private var draft: String
    @State private var isEditing = false
    @State private var isSaving = false
    @FocusState private var isFocused: Bool

    public init(
        label: String,
        placeholder: String,
        value: String,
        allowsEmpty: Bool = false,
        lineLimit: ClosedRange<Int> = 1...2,
        alignment: TextAlignment = .leading,
        font: Font = .callout,
        outsetsTextField: Bool = true,
        onCommit: @escaping @MainActor (String) async -> Bool
    ) {
        self.label = label; self.placeholder = placeholder; self.value = value
        self.allowsEmpty = allowsEmpty; self.lineLimit = lineLimit; self.alignment = alignment
        self.font = font; self.outsetsTextField = outsetsTextField; self.onCommit = onCommit
        _draft = State(initialValue: value)
    }

    /// 归一化提交值：不允许为空时全空白返回 `nil`（回退原值），未变化返回 `nil`（不发请求）
    public static func normalizedCommit(_ draft: String, current: String, allowsEmpty: Bool = false) -> String? {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty, !allowsEmpty { return nil }
        guard trimmed != current else { return nil }
        return trimmed
    }

    public var body: some View {
        fieldBody
            .disabled(isSaving)
            .onChange(of: value) { _, newValue in
                if !isActiveEditing, !isSaving { draft = newValue }
            }
            .onDisappear { commitDraft() }
    }

    private var isActiveEditing: Bool {
        #if os(macOS)
        isEditing
        #else
        isFocused
        #endif
    }

    @ViewBuilder
    private var fieldBody: some View {
        #if os(macOS)
        Group {
            if isEditing {
                HStack(spacing: DS.Spacing.sm) {
                    macTextField
                        .focused($isFocused)
                        .onSubmit(commitDraft)
                        .onExitCommand { draft = value; isEditing = false }
                        .onAppear { DispatchQueue.main.async { isFocused = true } }
                        .onChange(of: isFocused) { was, now in if was, !now, isEditing { commitDraft() } }
                    iconButton("checkmark", help: L("完成", "Done"), action: commitDraft)
                }
                .dismissEditingOnOutsideTap(isActive: isEditing, onDismiss: commitDraft)
            } else {
                ZStack(alignment: alignment == .trailing ? .trailing : .leading) {
                    macTextField.hidden().allowsHitTesting(false)
                    HStack(spacing: DS.Spacing.sm) {
                        if alignment == .trailing { Spacer(minLength: 0) }
                        Text(draft.isEmpty ? placeholder : draft)
                            .font(font)
                            .foregroundStyle(draft.isEmpty ? .tertiary : .primary)
                            .multilineTextAlignment(alignment)
                            .lineLimit(lineLimit.upperBound)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                        if alignment != .trailing { Spacer(minLength: DS.Spacing.xs) }
                        iconButton("pencil", help: L("编辑\(label)", "Edit \(label)")) { isEditing = true }
                    }
                }
            }
        }
        .frame(minHeight: DS.Control.editableRowMinHeight)
        #else
        TextField(placeholder, text: $draft, axis: lineLimit.upperBound > 1 ? .vertical : .horizontal)
            .focused($isFocused)
            .multilineTextAlignment(alignment)
            .submitLabel(.done)
            .onSubmit(dismissAndCommitIOS)
            .onChange(of: isFocused) { was, now in if was, !now { commitDraft() } }
            .dismissEditingOnOutsideTap(isActive: isFocused, onDismiss: dismissAndCommitIOS)
        #endif
    }

    #if os(macOS)
    private func iconButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.subheadline)
                .frame(width: DS.Control.smallIconButtonSize, height: DS.Control.smallIconButtonSize)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .hoverIconButton()
        .accessibilityLabel(help)
        .help(help)
    }

    private var macTextField: some View {
        TextField(label, text: $draft, prompt: Text(placeholder), axis: lineLimit.upperBound > 1 ? .vertical : .horizontal)
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .font(font)
            .multilineTextAlignment(alignment)
            .lineLimit(lineLimit)
            .padding(.horizontal, outsetsTextField ? -DS.Spacing.sm : 0)
    }
    #else
    private func dismissAndCommitIOS() {
        isFocused = false
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        commitDraft()
    }
    #endif

    private func commitDraft() {
        isEditing = false
        guard !isSaving else { return }
        guard let nextValue = Self.normalizedCommit(draft, current: value, allowsEmpty: allowsEmpty) else {
            draft = value
            return
        }
        draft = nextValue
        isSaving = true
        let previous = value
        Task { @MainActor in
            let ok = await onCommit(nextValue)
            isSaving = false
            if !ok { draft = previous }
        }
    }
}

/// 原生分组 `Form` 内的可编辑名称行（Mac 与 iOS 共用）：归档只读，活跃态直接复用 `InlineEditableField`。
public struct DetailEditableTextRow: View {
    let label: String
    let placeholder: String
    let value: String
    let isEditable: Bool
    let onCommit: @MainActor (String) async -> Bool

    public init(
        label: String,
        placeholder: String,
        value: String,
        isEditable: Bool = true,
        onCommit: @escaping @MainActor (String) async -> Bool
    ) {
        self.label = label; self.placeholder = placeholder; self.value = value
        self.isEditable = isEditable; self.onCommit = onCommit
    }

    public var body: some View {
        LabeledContent(label) {
            if isEditable {
                InlineEditableField(
                    label: label,
                    placeholder: placeholder,
                    value: value,
                    lineLimit: 1...1,
                    alignment: .trailing,
                    font: .body,
                    outsetsTextField: false,
                    onCommit: onCommit
                )
            } else {
                Text(value)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
                    .textSelection(.enabled)
            }
        }
    }
}

// MARK: - 点击输入区外空白失焦（双端统一）

extension View {
    /// 编辑态下点击输入区外空白或非输入区域时触发失焦提交，不拦截按钮、菜单与文本框自身操作
    public func dismissEditingOnOutsideTap(isActive: Bool, onDismiss: @escaping () -> Void) -> some View {
        background(OutsideTapDismissBridge(isActive: isActive, onDismiss: onDismiss))
    }
}

#if canImport(UIKit)
private struct OutsideTapDismissBridge: UIViewRepresentable {
    let isActive: Bool
    let onDismiss: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(isActive: isActive, onDismiss: onDismiss) }

    func makeUIView(context: Context) -> AnchorView {
        let view = AnchorView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        view.onWindowChange = { [weak c = context.coordinator] in c?.attachIfNeeded(from: $0) }
        return view
    }

    func updateUIView(_ uiView: AnchorView, context: Context) {
        context.coordinator.isActive = isActive
        context.coordinator.onDismiss = onDismiss
        context.coordinator.attachIfNeeded(from: uiView)
    }

    static func dismantleUIView(_ uiView: AnchorView, coordinator: Coordinator) { coordinator.detach() }

    final class AnchorView: UIView {
        var onWindowChange: ((AnchorView) -> Void)?
        override func didMoveToWindow() { super.didMoveToWindow(); onWindowChange?(self) }
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var isActive: Bool
        var onDismiss: () -> Void
        private weak var attachedView: UIView?
        private var tap: UITapGestureRecognizer?

        init(isActive: Bool, onDismiss: @escaping () -> Void) { self.isActive = isActive; self.onDismiss = onDismiss }

        func attachIfNeeded(from anchor: UIView) {
            guard anchor.window != nil, let host = Self.hostingRoot(from: anchor), attachedView !== host else { return }
            detach()
            let gesture = UITapGestureRecognizer(target: self, action: #selector(handleTap))
            gesture.cancelsTouchesInView = false
            gesture.delegate = self
            host.addGestureRecognizer(gesture)
            attachedView = host
            tap = gesture
        }

        func detach() {
            if let tap { attachedView?.removeGestureRecognizer(tap) }
            attachedView = nil; tap = nil
        }

        @objc private func handleTap() { if isActive { onDismiss() } }

        func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard isActive, let view = touch.view else { return isActive }
            return !sequence(first: view, next: \.superview).contains { $0 is UITextInput || $0 is UIControl }
        }

        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

        private static func hostingRoot(from view: UIView) -> UIView? {
            sequence(first: view as UIResponder, next: \.next).compactMap { ($0 as? UIViewController)?.view }.first
        }
    }
}
#elseif canImport(AppKit)
/// macOS 外部点击失焦判定（独立暴露便于单测验证命中边界）
@MainActor
public enum MacOutsideTapPolicy {
    /// 点击坐标落在编辑行锚点或其内部文本框之外时，视为需要失焦提交的外部点击
    public static func shouldDismiss(pointInContentView point: NSPoint, anchor: NSView, contentView: NSView) -> Bool {
        guard !anchor.bounds.contains(anchor.convert(point, from: contentView)) else { return false }
        let hitPoint = contentView.superview.map { contentView.convert(point, to: $0) } ?? point
        guard let hit = contentView.hitTest(hitPoint) else { return true }
        return !sequence(first: hit, next: \.superview)
            .contains { $0 === anchor || $0 is NSText || $0 is NSTextField }
    }
}

private struct OutsideTapDismissBridge: NSViewRepresentable {
    let isActive: Bool
    let onDismiss: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(isActive: isActive, onDismiss: onDismiss) }

    func makeNSView(context: Context) -> AnchorView {
        let view = AnchorView()
        view.onWindowChange = { [weak c = context.coordinator] in c?.attachIfNeeded(from: $0) }
        return view
    }

    func updateNSView(_ nsView: AnchorView, context: Context) {
        context.coordinator.isActive = isActive
        context.coordinator.onDismiss = onDismiss
        context.coordinator.attachIfNeeded(from: nsView)
    }

    static func dismantleNSView(_ nsView: AnchorView, coordinator: Coordinator) { coordinator.detach() }

    final class AnchorView: NSView {
        var onWindowChange: ((AnchorView) -> Void)?
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); onWindowChange?(self) }
    }

    @MainActor
    final class Coordinator: NSObject, NSGestureRecognizerDelegate {
        var isActive: Bool
        var onDismiss: () -> Void
        private weak var anchorView: NSView?
        private weak var attachedView: NSView?
        private var click: NSClickGestureRecognizer?

        init(isActive: Bool, onDismiss: @escaping () -> Void) { self.isActive = isActive; self.onDismiss = onDismiss }

        func attachIfNeeded(from anchor: NSView) {
            anchorView = anchor
            guard let contentView = anchor.window?.contentView, attachedView !== contentView else {
                if anchor.window == nil { detach() }
                return
            }
            detach()
            let gesture = NSClickGestureRecognizer(target: self, action: #selector(handleClick))
            gesture.delaysPrimaryMouseButtonEvents = false
            gesture.delegate = self
            contentView.addGestureRecognizer(gesture)
            attachedView = contentView
            click = gesture
        }

        func detach() {
            if let click { attachedView?.removeGestureRecognizer(click) }
            attachedView = nil; click = nil
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: NSGestureRecognizer) -> Bool {
            guard isActive, let anchor = anchorView, let contentView = attachedView else { return false }
            return MacOutsideTapPolicy.shouldDismiss(pointInContentView: gestureRecognizer.location(in: contentView), anchor: anchor, contentView: contentView)
        }

        @objc private func handleClick() {
            guard isActive else { return }
            attachedView?.window?.makeFirstResponder(nil)
            onDismiss()
        }
    }
}
#endif
