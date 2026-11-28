import AgentBotCore
import AppKit
import Carbon
import SwiftUI

/// 主窗口全局唤起快捷键录制（含恢复默认）
struct HotKeyRecorder: View {
    @Bindable var state: AppState

    var body: some View {
        HotKeyRecorderControl(
            state: state,
            currentCombo: state.quickEntryHotKey,
            placeholder: HotKeyManager.quickEntry.display,
            isUnavailable: state.isQuickEntryHotKeyUnavailable,
            resetSymbol: state.featureSettings.quickEntryHotKey != nil ? "arrow.uturn.backward" : nil,
            resetHelp: "恢复为 \(HotKeyManager.quickEntry.display)",
            conflictCheck: { combo in state.hotKeyConflictName(for: combo, excludingMain: true) },
            onUpdate: { state.updateQuickEntryHotKey($0) },
            onReset: { state.updateQuickEntryHotKey(nil) }
        )
    }
}

/// 单个 Bot 专属全局快捷键录制（按下直接切换该 Bot 独立窗口，支持清空）
struct BotHotKeyRecorder: View {
    @Bindable var state: AppState
    let bot: Bot

    private var isUnavailable: Bool {
        guard let combo = bot.hotKey else { return false }
        return state.unavailableHotKeys.contains(combo)
    }

    var body: some View {
        HotKeyRecorderControl(
            state: state,
            currentCombo: bot.hotKey,
            placeholder: "点击录制",
            isUnavailable: isUnavailable,
            resetSymbol: bot.hotKey != nil ? "xmark.circle.fill" : nil,
            resetHelp: "清除快捷键",
            conflictCheck: { combo in state.hotKeyConflictName(for: combo, excludingBotId: bot.id) },
            onUpdate: { state.updateBotHotKey($0, for: bot) },
            onReset: { state.updateBotHotKey(nil, for: bot) }
        )
    }
}

/// 通用全局快捷键录制控件：点按后按下新组合（需含 ⌘ / ⌥ / ⌃），Esc 取消，自动检测应用内冲突
private struct HotKeyRecorderControl: View {
    @Bindable var state: AppState
    let currentCombo: HotKeyCombo?
    let placeholder: String
    let isUnavailable: Bool
    let resetSymbol: String?
    let resetHelp: String
    let conflictCheck: (HotKeyCombo) -> String?
    let onUpdate: (HotKeyCombo) -> Void
    let onReset: () -> Void

    @State private var monitor: Any?
    @State private var conflictTarget: String?

    /// 有专门名称的按键（其余按键使用键盘上的字符）
    private static let keyNames: [Int: String] = [
        kVK_Space: "Space", kVK_Return: "↩", kVK_Tab: "⇥", kVK_Delete: "⌫", kVK_ForwardDelete: "⌦",
        kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6",
        kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12"
    ]

    private var isRecording: Bool { monitor != nil }

    var body: some View {
        HStack(spacing: 6) {
            if let conflictTarget, !isRecording {
                Text("与「\(conflictTarget)」冲突")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(1)
            } else if isUnavailable, !isRecording {
                Text("已被占用")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            if let resetSymbol, !isRecording {
                Button(resetHelp, systemImage: resetSymbol) {
                    conflictTarget = nil
                    onReset()
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help(resetHelp)
            }
            Button {
                isRecording ? stop() : start()
            } label: {
                Text(isRecording ? "按下快捷键…" : (currentCombo?.display ?? placeholder))
                    .foregroundStyle(currentCombo == nil && !isRecording ? .secondary : .primary)
            }
            .help(isRecording ? "按 Esc 取消" : "点按后按下含 ⌘ / ⌥ / ⌃ 的快捷键")
        }
        .onDisappear(perform: stop)
    }

    private func start() {
        conflictTarget = nil
        state.isRecordingHotKey = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if Int(event.keyCode) == kVK_Escape {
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
