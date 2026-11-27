import AgentBotCore
import Carbon
import Foundation

/// 全局快捷键管理器：整体替换式注册（唤起浮窗 + 各 Bot 的专属快捷键）
@MainActor
final class HotKeyManager {
    /// Carbon HotKey 签名（"AGBT"）
    private static let hotKeySignature: OSType = 0x4147_4254

    /// 默认唤起浮窗的快捷键 ⌥Space
    static let quickEntry = HotKeyCombo(keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey), display: "⌥Space")

    private var eventHandlerRef: EventHandlerRef?
    private var hotKeyRefs: [EventHotKeyRef] = []
    private var actions: [UInt32: @MainActor () -> Void] = [:]

    /// 用新的一组快捷键替换当前全部注册；返回被系统或其他 App 占用而注册失败的快捷键
    @discardableResult
    func replaceAll(_ bindings: [(combo: HotKeyCombo, action: @MainActor () -> Void)]) -> [HotKeyCombo] {
        installHandlerIfNeeded()
        hotKeyRefs.forEach { UnregisterEventHotKey($0) }
        hotKeyRefs = []
        actions = [:]

        var failed: [HotKeyCombo] = []
        for (index, binding) in bindings.enumerated() {
            let id = UInt32(index + 1)
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(
                binding.combo.keyCode,
                binding.combo.modifiers,
                EventHotKeyID(signature: Self.hotKeySignature, id: id),
                GetApplicationEventTarget(),
                0,
                &ref
            )
            if status == noErr, let ref {
                hotKeyRefs.append(ref)
                actions[id] = binding.action
            } else {
                failed.append(binding.combo)
            }
        }
        return failed
    }

    func unregister() {
        replaceAll([])
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }
    }

    private func installHandlerIfNeeded() {
        guard eventHandlerRef == nil else { return }
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let callback: EventHandlerUPP = { _, event, userData in
            guard let event, let userData else { return noErr }
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID
            )
            guard status == noErr else { return noErr }
            let manager = Unmanaged<HotKeyManager>.fromOpaque(userData).takeUnretainedValue()
            let id = hotKeyID.id
            Task { @MainActor in manager.actions[id]?() }
            return noErr
        }
        InstallEventHandler(
            GetApplicationEventTarget(),
            callback,
            1,
            &eventType,
            Unmanaged.passUnretained(self).toOpaque(),
            &eventHandlerRef
        )
    }
}
