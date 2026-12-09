import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import Observation
import OSLog
import SwiftUI

/// Mac 全局划词浮条控制器（参考 Easydict 避坑与低功耗架构）：
/// - 平时只监听低频鼠标/键盘事件，绝不常驻监听 `mouseMoved` / `scrollWheel`；
/// - 仅识别有效拖拽、双击、三击手势，抬起后延迟 100ms 走纯 AX 零侵入读选区（不模拟 ⌘C、不碰剪贴板、跳过密码框）；
/// - 浮条采用非激活态 Liquid Glass `NSPanel`，悬停头像显示名称气泡，点击目标将选区填入输入框并打开窗口聚焦编辑。
@MainActor
final class SelectionPopupController {
    /// 左键抬起后等待目标 App 完成选区落定的延迟时长
    private static let captureDelay: Duration = .milliseconds(100)
    /// 浮条显示期间 `mouseMoved` 节流间隔（避免高频移动耗 CPU）
    private static let mouseMovedThrottleInterval: TimeInterval = 0.1
    /// 浮条最多直接展示的 Bot / 群聊头像数量
    private static let maxVisibleTargets = 6
    /// 模拟复制键虚拟键码（'c'），浮条显示时按 ⌘C 不收起浮条
    private static let keyCodeC: UInt16 = 8
    /// 划词浮条诊断日志（仅记录状态与结果，不输出选区正文）
    private static let logger = Logger(subsystem: "com.maskzh.LuluBot", category: "SelectionPopup")

    private let state: AppState
    private let onSelectTarget: (ContextEnvelope, ChatTarget) -> Void

    private var isEnabled = false
    private var triggerEvaluator = SelectionTriggerEvaluator()
    private var visibility = SelectionPopupVisibility()
    private var lastMouseMovedCheckAt: TimeInterval = 0
    private var pendingCaptureTask: Task<Void, Never>?

    private var lowFreqGlobalMonitor: Any?
    private var localDismissMonitor: Any?
    private var highFreqGlobalMonitor: Any?
    private var appDeactivateObserver: NSObjectProtocol?

    private let panelState = SelectionPopupState()
    private var panel: SelectionPopupPanel?
    private let tooltipState = SelectionTooltipState()
    private var tooltipPanel: SelectionTooltipPanel?
    private var hoveredTargetId: String?

    init(
        state: AppState,
        onSelectTarget: @escaping (ContextEnvelope, ChatTarget) -> Void
    ) {
        self.state = state
        self.onSelectTarget = onSelectTarget
    }

    /// 同步开关与权限状态：开启时才安装低频全局监听，关闭时彻底摘除并收起浮条
    func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        isEnabled = enabled
        Self.logger.info("selection popup enabled=\(enabled, privacy: .public)")
        if enabled {
            startLowFrequencyMonitors()
        } else {
            stopAllMonitors()
            dismiss()
        }
    }

    /// 立即收起浮条与悬停名称气泡并清理临时高频监听
    func dismiss() {
        pendingCaptureTask?.cancel()
        pendingCaptureTask = nil
        stopHighFrequencyMonitor()
        visibility.reset()
        hoveredTargetId = nil
        hideTooltip()
        panelState.envelope = nil
        panel?.orderOut(nil)
    }

    // MARK: - 事件监听生命周期

    private func startLowFrequencyMonitors() {
        stopAllMonitors()
        // 空闲态仅监听低频鼠标事件，绝不监听全局按键、滚轮或鼠标移动
        let globalMask: NSEvent.EventTypeMask = [
            .leftMouseDown,
            .leftMouseDragged,
            .leftMouseUp,
            .rightMouseDown,
        ]
        lowFreqGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: globalMask) { [weak self] event in
            MainActor.assumeIsolated { self?.handleGlobalEvent(event) }
        }
        // 切回 LuluBot 自身窗口点击或按键时收起浮条
        localDismissMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, let panel = self.panel, panel.isVisible else { return }
                if event.window !== panel {
                    self.dismiss()
                }
            }
            return event
        }
        // 切换应用时仅收起已展示的浮条，不清空进行中的鼠标拖拽（兼容「点击未激活窗口并顺手划词」）
        appDeactivateObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.panel?.isVisible == true else { return }
                self.dismiss()
            }
        }
    }

    private func stopAllMonitors() {
        if let monitor = lowFreqGlobalMonitor {
            NSEvent.removeMonitor(monitor)
            lowFreqGlobalMonitor = nil
        }
        if let monitor = localDismissMonitor {
            NSEvent.removeMonitor(monitor)
            localDismissMonitor = nil
        }
        if let observer = appDeactivateObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            appDeactivateObserver = nil
        }
        stopHighFrequencyMonitor()
    }

    /// 仅在浮条可见时安装滚轮、节流鼠标移动与按键收起监听，关闭时立刻注销
    private func startHighFrequencyMonitor() {
        stopHighFrequencyMonitor()
        visibility.reset()
        lastMouseMovedCheckAt = 0
        highFreqGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.scrollWheel, .mouseMoved, .keyDown]) { [weak self] event in
            MainActor.assumeIsolated { self?.handleHighFrequencyEvent(event) }
        }
    }

    private func stopHighFrequencyMonitor() {
        if let monitor = highFreqGlobalMonitor {
            NSEvent.removeMonitor(monitor)
            highFreqGlobalMonitor = nil
        }
    }

    // MARK: - 手势与收起处理

    private func handleGlobalEvent(_ event: NSEvent) {
        let mouseLocation = NSEvent.mouseLocation
        switch event.type {
        case .leftMouseDown:
            pendingCaptureTask?.cancel()
            pendingCaptureTask = nil
            // 点击浮条内部交给浮条按钮自身处理，不在这里收起
            if let panel, panel.isVisible, panel.frame.contains(mouseLocation) {
                triggerEvaluator.reset()
                return
            }
            if panel?.isVisible == true {
                dismiss()
            }
            triggerEvaluator.recordLeftMouseDown(at: mouseLocation)

        case .leftMouseDragged:
            triggerEvaluator.recordLeftMouseDragged(at: mouseLocation)

        case .leftMouseUp:
            guard triggerEvaluator.evaluateLeftMouseUp(at: mouseLocation, clickCount: event.clickCount) else {
                return
            }
            scheduleSelectionCapture(anchor: mouseLocation)

        case .rightMouseDown:
            triggerEvaluator.reset()
            if let panel, panel.isVisible, !panel.frame.contains(mouseLocation) {
                dismiss()
            }

        default:
            break
        }
    }

    private func handleHighFrequencyEvent(_ event: NSEvent) {
        guard let panel, panel.isVisible else {
            stopHighFrequencyMonitor()
            return
        }
        switch event.type {
        case .scrollWheel:
            if visibility.shouldDismissOnScroll(deltaY: event.scrollingDeltaY) {
                dismiss()
            }
        case .mouseMoved:
            let now = ProcessInfo.processInfo.systemUptime
            guard now - lastMouseMovedCheckAt >= Self.mouseMovedThrottleInterval else { return }
            lastMouseMovedCheckAt = now
            if SelectionPopupVisibility.shouldDismissOnMouseMove(point: NSEvent.mouseLocation, panelFrame: panel.frame) {
                dismiss()
            }
        case .keyDown:
            // 参考 Easydict：划词后按 ⌘C 复制时不打断浮条，其余按键（含 Esc）立即收起
            if event.keyCode == Self.keyCodeC, event.modifierFlags.contains(.command) {
                return
            }
            dismiss()
        default:
            break
        }
    }

    // MARK: - 选区抓取与浮条展示

    private func scheduleSelectionCapture(anchor: CGPoint) {
        pendingCaptureTask?.cancel()
        guard let frontApp = NSWorkspace.shared.frontmostApplication,
              frontApp.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              !SelectionCapturePolicy.shouldIgnoreBundle(frontApp.bundleIdentifier),
              !state.railTargets.isEmpty else {
            return
        }
        let targetPID = frontApp.processIdentifier
        let bundleID = frontApp.bundleIdentifier ?? "unknown"
        pendingCaptureTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.captureDelay)
            guard !Task.isCancelled, let self, self.isEnabled else { return }
            guard let currentFront = NSWorkspace.shared.frontmostApplication,
                  currentFront.processIdentifier == targetPID else {
                return
            }
            guard let envelope = await self.state.captureSelectionForPopup(for: currentFront) else {
                Self.logger.debug("no selection captured for bundle=\(bundleID, privacy: .public)")
                return
            }
            guard !Task.isCancelled, self.isEnabled,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == targetPID else {
                return
            }
            Self.logger.info("present popup bundle=\(bundleID, privacy: .public) chars=\(envelope.selectedText?.count ?? 0, privacy: .public)")
            self.present(envelope: envelope, anchor: anchor)
        }
    }

    private func present(envelope: ContextEnvelope, anchor: CGPoint) {
        let targets = Array(state.railTargets.prefix(Self.maxVisibleTargets))
        guard !targets.isEmpty else { return }

        panelState.envelope = envelope

        let panel = ensurePanel()
        panel.hostingView.invalidateIntrinsicContentSize()
        panel.hostingView.layoutSubtreeIfNeeded()
        let fittingSize = panel.hostingView.fittingSize
        guard fittingSize.width > 0, fittingSize.height > 0 else {
            Self.logger.error("popup fittingSize invalid: \(fittingSize.width, privacy: .public)x\(fittingSize.height, privacy: .public)")
            return
        }
        let screen = NSScreen.screens.first { $0.frame.contains(anchor) } ?? NSScreen.main
        let visibleFrame = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let targetFrame = SelectionPopupLayout.panelFrame(
            anchor: anchor,
            panelSize: fittingSize,
            visibleScreen: visibleFrame
        )
        panel.setFrame(targetFrame, display: true)
        panel.orderFrontRegardless()
        startHighFrequencyMonitor()
    }

    private func ensurePanel() -> SelectionPopupPanel {
        if let existing = panel { return existing }
        let rootView = SelectionPopupView(
            state: state,
            popupState: panelState,
            maxVisibleTargets: Self.maxVisibleTargets,
            onTapTarget: { [weak self] target in
                self?.handleTargetTap(target)
            },
            onHoverTarget: { [weak self] target, index, hovering in
                self?.handleTargetHover(target, index: index, hovering: hovering)
            }
        )
        let created = SelectionPopupPanel(rootView: rootView)
        panel = created
        return created
    }

    private func handleTargetTap(_ target: ChatTarget) {
        guard let envelope = panelState.envelope else {
            dismiss()
            return
        }
        dismiss()
        onSelectTarget(envelope, target)
    }

    private func handleTargetHover(_ target: ChatTarget, index: Int, hovering: Bool) {
        guard let panel, panel.isVisible else {
            hoveredTargetId = nil
            hideTooltip()
            return
        }
        if hovering {
            hoveredTargetId = target.id
            showTooltip(for: target, at: index, panel: panel)
        } else if hoveredTargetId == target.id {
            hoveredTargetId = nil
            hideTooltip()
        }
    }

    private func showTooltip(for target: ChatTarget, at index: Int, panel: SelectionPopupPanel) {
        tooltipState.title = target.name
        let tip = ensureTooltipPanel()
        tip.hostingView.invalidateIntrinsicContentSize()
        tip.hostingView.layoutSubtreeIfNeeded()
        let fittingSize = tip.hostingView.fittingSize
        guard fittingSize.width > 0, fittingSize.height > 0 else { return }

        let anchorCenterX = panel.frame.minX
            + SelectionPopupView.outerPadding
            + SelectionPopupView.capsulePadding
            + CGFloat(index) * (SelectionPopupView.avatarButtonSize + DS.Spacing.xxs)
            + SelectionPopupView.avatarButtonSize / 2
        let screen = NSScreen.screens.first { $0.frame.intersects(panel.frame) } ?? NSScreen.main
        let visibleFrame = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        // 主浮条与名称气泡各自外圈已有 DS.Spacing.xs 投影留白，重叠一层留白使视觉间距恰好为 DS.Spacing.xs
        let frame = SelectionPopupLayout.tooltipFrame(
            anchorCenterX: anchorCenterX,
            panelFrame: panel.frame,
            tooltipSize: fittingSize,
            visibleScreen: visibleFrame,
            overlap: SelectionPopupView.outerPadding
        )
        tip.setFrame(frame, display: true)
        tip.orderFrontRegardless()
    }

    private func hideTooltip() {
        tooltipPanel?.orderOut(nil)
    }

    private func ensureTooltipPanel() -> SelectionTooltipPanel {
        if let existing = tooltipPanel { return existing }
        let created = SelectionTooltipPanel(rootView: SelectionTooltipView(tooltipState: tooltipState))
        tooltipPanel = created
        return created
    }
}

// MARK: - 浮条状态与非激活态 Liquid Glass 面板

@MainActor
@Observable
private final class SelectionPopupState {
    var envelope: ContextEnvelope?
}

@MainActor
@Observable
private final class SelectionTooltipState {
    var title: String = ""
}

private final class SelectionPopupPanel: NSPanel {
    let hostingView: NSHostingView<SelectionPopupView>

    init(rootView: SelectionPopupView) {
        self.hostingView = NSHostingView(rootView: rootView)
        super.init(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = .floating
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        hidesOnDeactivate = false
        isMovable = false
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient, .ignoresCycle]
        contentView = hostingView
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// 悬停 Bot 名称气泡窗口（不响应鼠标事件，跟随目标头像定位，避免主浮条尺寸跳动）
private final class SelectionTooltipPanel: NSPanel {
    let hostingView: NSHostingView<SelectionTooltipView>

    init(rootView: SelectionTooltipView) {
        self.hostingView = NSHostingView(rootView: rootView)
        super.init(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = .floating
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        hidesOnDeactivate = false
        isMovable = false
        ignoresMouseEvents = true
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient, .ignoresCycle]
        contentView = hostingView
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// 悬停 Bot 名称的 Liquid Glass 轻气泡
private struct SelectionTooltipView: View {
    let tooltipState: SelectionTooltipState
    /// 名称气泡最大宽度，避免极长名称横向过宽
    private static let maxLabelWidth: CGFloat = DS.Control.inlinePillMaxWidth

    var body: some View {
        Text(tooltipState.title)
            .font(.caption.weight(.medium))
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(maxWidth: Self.maxLabelWidth)
            .fixedSize(horizontal: true, vertical: true)
            .padding(.horizontal, DS.Spacing.md)
            .padding(.vertical, DS.Spacing.xs)
            .glassEffect(.regular, in: .capsule)
            // 留出少量外边距避免 Liquid Glass 边缘投影被无边框窗口裁切
            .padding(SelectionPopupView.outerPadding)
    }
}

/// 划词浮条内容：Liquid Glass 紧凑胶囊，横向排列 Bot / 群聊头像（悬停显示名称，点击默认进入编辑）
private struct SelectionPopupView: View {
    @Bindable var state: AppState
    let popupState: SelectionPopupState
    let maxVisibleTargets: Int
    let onTapTarget: (ChatTarget) -> Void
    let onHoverTarget: (ChatTarget, Int, Bool) -> Void

    /// 头像按钮直径（紧凑点击热区与圆形悬停高亮）
    static let avatarButtonSize: CGFloat = DS.Avatar.md
    /// 头像尺寸
    private static let avatarSize: CGFloat = DS.Avatar.sm
    /// 胶囊内边距（与头像按钮圆严格同心：12pt 半径 + 4pt 内边距 = 16pt 胶囊端圆半径）
    static let capsulePadding: CGFloat = DS.Spacing.xs
    /// 窗口外缘给 Liquid Glass 投影预留的透明留白
    static let outerPadding: CGFloat = DS.Spacing.xs
    /// 紧凑胶囊高度（头像按钮直径 + 上下内边距）
    private static let capsuleHeight: CGFloat = avatarButtonSize + capsulePadding * 2

    private var visibleTargets: [ChatTarget] {
        Array(state.railTargets.prefix(maxVisibleTargets))
    }

    var body: some View {
        HStack(spacing: DS.Spacing.xxs) {
            ForEach(Array(visibleTargets.enumerated()), id: \.element.id) { index, target in
                targetButton(target, index: index)
            }
        }
        .padding(.horizontal, Self.capsulePadding)
        .frame(height: Self.capsuleHeight)
        .glassEffect(.regular, in: .capsule)
        // 留出少量外边距避免 Liquid Glass 边缘投影被无边框窗口裁切
        .padding(Self.outerPadding)
    }

    private func targetButton(_ target: ChatTarget, index: Int) -> some View {
        Button {
            onTapTarget(target)
        } label: {
            Group {
                switch target {
                case .bot(let bot):
                    BotAvatar(bot: bot, size: Self.avatarSize, status: state.status(of: bot).state)
                case .group(let group):
                    GroupAvatar(
                        members: state.members(of: target),
                        size: Self.avatarSize,
                        isBusy: !state.busyMembers(of: group).isEmpty
                    )
                }
            }
            .frame(width: Self.avatarButtonSize, height: Self.avatarButtonSize)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .hoverRow(in: Circle())
        .onHover { hovering in
            onHoverTarget(target, index, hovering)
        }
        .accessibilityLabel(L("发送到 \(target.name)", "Compose for \(target.name)"))
    }
}
