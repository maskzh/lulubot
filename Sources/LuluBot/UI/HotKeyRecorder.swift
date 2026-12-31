import LuluBotClient
import LuluBotCore
import AppKit
import Carbon
import LuluBotDesign
import SwiftUI

/// 主窗口全局唤起快捷键录制（支持录制与一键取消）
struct HotKeyRecorder: View {
    @Bindable var state: AppState

    var body: some View {
        HotKeyRecorderControl(
            state: state,
            currentCombo: state.quickEntryHotKey,
            isUnavailable: state.isQuickEntryHotKeyUnavailable,
            conflictCheck: { combo in state.hotKeyConflictName(for: combo, excludingMain: true) },
            onUpdate: { state.updateQuickEntryHotKey($0) },
            onClear: { state.updateQuickEntryHotKey(nil) }
        )
    }
}

/// 单个 Bot 专属全局快捷键录制（按下直接切换该 Bot 独立窗口，支持录制与一键取消）
struct BotHotKeyRecorder: View {
    @Bindable var state: AppState
    let bot: Bot
    let connection: MacConnection

    private var isUnavailable: Bool {
        guard let combo = bot.hotKey else { return false }
        return state.unavailableHotKeys.contains(combo)
    }

    var body: some View {
        HotKeyRecorderControl(
            state: state,
            currentCombo: bot.hotKey,
            isUnavailable: isUnavailable,
            conflictCheck: { combo in
                state.hotKeyConflictName(
                    for: combo,
                    excludingRef: ConversationRef(serverId: connection.id, conversationId: bot.id)
                )
            },
            onUpdate: { state.updateBotHotKey($0, for: bot, on: connection) },
            onClear: { state.updateBotHotKey(nil, for: bot, on: connection) }
        )
    }
}

/// 标准 macOS 快捷键录制槽位：中性圆角框 + 居中 SF Pro 键帽文本 + 内置一键取消「×」；录制态高亮品牌色边框，支持 Esc 取消、⌫ 清空
private struct HotKeyRecorderControl: View {
    @Bindable var state: AppState
    let currentCombo: HotKeyCombo?
    let isUnavailable: Bool
    let conflictCheck: (HotKeyCombo) -> String?
    let onUpdate: (HotKeyCombo) -> Void
    let onClear: () -> Void

    @State private var monitor: Any?
    @State private var conflictTarget: String?
    @State private var isHovering = false

    /// 有专门名称的按键（其余按键使用键盘上的字符）
    private static let keyNames: [Int: String] = [
        kVK_Space: "Space", kVK_Return: "↩", kVK_Tab: "⇥", kVK_Delete: "⌫", kVK_ForwardDelete: "⌦",
        kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6",
        kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12"
    ]

    private var isRecording: Bool { monitor != nil }

    private var borderColor: Color {
        if isRecording { return BrandTheme.accent }
        if isUnavailable || conflictTarget != nil { return DS.StatusColor.error }
        return isHovering ? DS.Stroke.hoverBorder : DS.Stroke.controlBorder
    }

    var body: some View {
        HStack(spacing: DS.Spacing.md) {
            if let conflictTarget, !isRecording {
                Text(L("与「\(conflictTarget)」冲突", "Conflicts with \"\(conflictTarget)\""))
                    .font(.subheadline)
                    .foregroundStyle(DS.StatusColor.error)
                    .lineLimit(1)
            } else if isUnavailable, !isRecording {
                Text(L("已被占用", "In use"))
                    .font(.subheadline)
                    .foregroundStyle(DS.StatusColor.error)
            }

            HStack(spacing: DS.Spacing.xs) {
                Button {
                    isRecording ? stop() : start()
                } label: {
                    Group {
                        if isRecording {
                            Text(L("按下快捷键…", "Press shortcut…"))
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                        } else if let display = currentCombo?.display {
                            Text(display)
                                .font(DS.Typography.shortcut)
                                .tracking(DS.Typography.shortcutTracking)
                                .foregroundStyle(.primary)
                        } else {
                            Text(L("录制快捷键", "Record Shortcut"))
                                .font(.subheadline)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if isRecording {
                    Button {
                        stop()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.subheadline)
                            .symbolRenderingMode(.hierarchical)
                    }
                    .buttonStyle(.plain)
                    .hoverTextButton()
                    .accessibilityLabel(L("取消录制", "Cancel Recording"))
                    .help(L("取消录制 (Esc)", "Cancel Recording (Esc)"))
                } else if currentCombo != nil {
                    Button {
                        conflictTarget = nil
                        onClear()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.subheadline)
                            .symbolRenderingMode(.hierarchical)
                    }
                    .buttonStyle(.plain)
                    .hoverTextButton()
                    .accessibilityLabel(L("取消快捷键", "Clear Shortcut"))
                    .help(L("取消快捷键", "Clear Shortcut"))
                }
            }
            .padding(.horizontal, DS.Spacing.md)
            .frame(
                minWidth: DS.Control.hotKeyMinWidth,
                maxWidth: DS.Control.hotKeyMaxWidth,
                minHeight: DS.Control.hotKeyHeight,
                maxHeight: DS.Control.hotKeyHeight
            )
            .background(DS.Surface.infoBadgeFill, in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
            .hairlineBorder(
                cornerRadius: DS.Radius.sm,
                color: borderColor,
                lineWidth: isRecording ? DS.Stroke.focus : DS.Stroke.hairline
            )
            .onHover { isHovering = $0 }
            .help(isRecording ? L("按下含 ⌘ / ⌥ / ⌃ 的组合，Esc 取消，⌫ 清空", "Press a combo with ⌘ / ⌥ / ⌃, Esc to cancel, ⌫ to clear") : L("点按录制快捷键", "Click to record shortcut"))
        }
        .onDisappear(perform: stop)
    }

    private func start() {
        conflictTarget = nil
        state.isRecordingHotKey = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let code = Int(event.keyCode)
            if code == kVK_Escape {
                stop()
                return nil
            }
            if (code == kVK_Delete || code == kVK_ForwardDelete),
               event.modifierFlags.intersection([.command, .option, .control]).isEmpty {
                onClear()
                stop()
                return nil
            }
            guard let combo = Self.combo(from: event) else {
                NSSound.beep()
                return nil
            }
            if let conflict = conflictCheck(combo) {
                conflictTarget = conflict
                NSSound.beep()
                stop()
                return nil
            }
            onUpdate(combo)
            stop()
            return nil
        }
    }

    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        state.isRecordingHotKey = false
    }

    /// 至少包含 ⌘ / ⌥ / ⌃ 之一才可作为全局快捷键
    private static func combo(from event: NSEvent) -> HotKeyCombo? {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard !flags.isDisjoint(with: [.command, .option, .control]) else { return nil }
        var carbon: UInt32 = 0
        var symbols = ""
        if flags.contains(.control) { carbon |= UInt32(controlKey); symbols += "⌃" }
        if flags.contains(.option) { carbon |= UInt32(optionKey); symbols += "⌥" }
        if flags.contains(.shift) { carbon |= UInt32(shiftKey); symbols += "⇧" }
        if flags.contains(.command) { carbon |= UInt32(cmdKey); symbols += "⌘" }
        let key = keyNames[Int(event.keyCode)] ?? event.charactersIgnoringModifiers?.uppercased() ?? "?"
        return HotKeyCombo(keyCode: UInt32(event.keyCode), modifiers: carbon, display: symbols + key)
    }
}
