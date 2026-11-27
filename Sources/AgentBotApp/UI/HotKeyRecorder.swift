import AgentBotCore
import AppKit
import Carbon
import SwiftUI

/// 唤起快捷键录制：点按后按下新组合（需含 ⌘ / ⌥ / ⌃），Esc 取消
struct HotKeyRecorder: View {
    @Bindable var state: AppState
    @State private var monitor: Any?

    /// 有专门名称的按键（其余按键使用键盘上的字符）
    private static let keyNames: [Int: String] = [
        kVK_Space: "Space", kVK_Return: "↩", kVK_Tab: "⇥", kVK_Delete: "⌫", kVK_ForwardDelete: "⌦",
        kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6",
        kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12"
    ]

    private var isRecording: Bool { monitor != nil }

    var body: some View {
        HStack(spacing: 8) {
            if state.isQuickEntryHotKeyUnavailable, !isRecording {
                Text("已被其他 App 占用")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            if state.featureSettings.quickEntryHotKey != nil, !isRecording {
                Button("恢复默认", systemImage: "arrow.uturn.backward") { state.updateQuickEntryHotKey(nil) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("恢复为 \(HotKeyManager.quickEntry.display)")
            }
            Button(isRecording ? "按下快捷键…" : state.quickEntryHotKey.display) {
                isRecording ? stop() : start()
            }
            .help(isRecording ? "按 Esc 取消" : "点按后按下新的快捷键")
        }
        .onDisappear(perform: stop)
    }

    private func start() {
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
            state.updateQuickEntryHotKey(combo)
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
