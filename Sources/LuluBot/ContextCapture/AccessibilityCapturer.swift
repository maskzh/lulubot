import AppKit
import ApplicationServices
import LuluBotCore
import Foundation

/// 精简版系统选区采集器：优先多路 AX 无侵入读选区（AXSelectedText → TextMarkerRange → SelectedTextRange），
/// 必要时经菜单栏「拷贝」可用性门控或无感剪贴板快照回退
@MainActor
final class AccessibilityCapturer {
    /// 快捷唤起剪贴板回退抓取选区的等待时长（毫秒，兼顾响应速度与 Electron 复制耗时）
    private static let clipboardFallbackDelayMillis: UInt64 = 65
    /// 划词浮条轮询剪贴板变化的时间间隔（毫秒）
    private static let pasteboardPollIntervalMillis: UInt64 = 5
    /// 划词浮条点击「编辑 → 拷贝」后等待剪贴板更新的上限（毫秒）
    private static let menuCopyTimeoutMillis: UInt64 = 80
    /// 划词浮条补发一次 ⌘C 后等待剪贴板更新的上限（毫秒）
    private static let shortcutCopyTimeoutMillis: UInt64 = 120
    /// 模拟复制键虚拟键码（'c'）
    private static let keyCodeC: CGKeyCode = 8
    /// 单次 AX 跨进程调用超时（秒），防止目标 App 无响应时卡住
    private nonisolated static let axMessagingTimeout: Float = 0.25
    /// WebKit / Chromium 选区文本标记属性名（字符串常量兼容各版本 SDK）
    private nonisolated static let selectedTextMarkerRangeAttribute = "AXSelectedTextMarkerRange"
    /// WebKit / Chromium 按文本标记范围取字符串的参数化属性名
    private nonisolated static let stringForTextMarkerRangeAttribute = "AXStringForTextMarkerRange"
    /// 菜单栏搜索「编辑」菜单的起始下标（通常为 Apple / App / File / Edit）
    private nonisolated static let editMenuPreferredIndex = 3
    /// 查找「拷贝」菜单项的最大递归深度（避免深层子菜单拖慢速度）
    private nonisolated static let maxMenuSearchDepth = 4
    /// 无额外修饰键（仅 ⌘）对应的 AXMenuItemCmdModifiers 数值
    private nonisolated static let commandOnlyMenuModifier = 0

    /// 检查（并可选弹窗引导）系统辅助功能权限
    static func isAccessibilityTrusted(prompt: Bool = false) -> Bool {
        let key = "AXTrustedCheckOptionPrompt" as CFString
        let options = [key: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    private enum AXReadOutcome: Sendable {
        case text(String, windowTitle: String?)
        case blocked
        case empty(windowTitle: String?)
    }

    /// 划词浮条专用异步选区读取：
    /// 1. 后台线程多路 AX 无侵入读取（AXSelectedText → TextMarkerRange → SelectedTextRange），自动跳过密码框；
    /// 2. AX 为空且允许剪贴板回退时，先核验前台应用菜单栏「拷贝」处于启用状态，再触发拷贝并在毫秒级还原原剪贴板。
    func captureSelectionForPopup(
        for app: NSRunningApplication,
        allowClipboardFallback: Bool
    ) async -> ContextEnvelope? {
        guard Self.isAccessibilityTrusted(prompt: false) else { return nil }
        let pid = app.processIdentifier
        let appName = app.localizedName
        let bundleID = app.bundleIdentifier

        let outcome = await Task.detached(priority: .userInitiated) {
            Self.readSelectionViaAX(pid: pid)
        }.value

        switch outcome {
        case .blocked:
            return nil
        case .text(let selected, let windowTitle):
            return ContextEnvelope(
                capturedAt: Date(),
                appName: appName,
                bundleIdentifier: bundleID,
                windowTitle: windowTitle,
                selectedText: selected
            )
        case .empty(let windowTitle):
            guard allowClipboardFallback,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
                return nil
            }
            guard let copiedText = await captureTextViaEnabledCopyMenu(pid: pid) else {
                return nil
            }
            return ContextEnvelope(
                capturedAt: Date(),
                appName: appName,
                bundleIdentifier: bundleID,
                windowTitle: windowTitle,
                selectedText: copiedText
            )
        }
    }

    /// 异步采集目标 App 的选中文本（优先多路 AX，失败时用非阻塞无感 ⌘C 剪贴板快照回退）
    func captureSelection(for app: NSRunningApplication, allowClipboardFallback: Bool = true) async -> ContextEnvelope {
        var envelope = ContextEnvelope(
            capturedAt: Date(),
            appName: app.localizedName,
            bundleIdentifier: app.bundleIdentifier
        )

        guard Self.isAccessibilityTrusted(prompt: false) else {
            return envelope
        }

        let pid = app.processIdentifier
        let outcome = await Task.detached(priority: .userInitiated) {
            Self.readSelectionViaAX(pid: pid)
        }.value

        switch outcome {
        case .blocked:
            return envelope
        case .text(let selected, let windowTitle):
            envelope.windowTitle = windowTitle
            envelope.selectedText = selected
            return envelope
        case .empty(let windowTitle):
            envelope.windowTitle = windowTitle
        }

        // 当 Electron / WebView / PDF / 访达 不暴露 AX 选区时，采用异步无感 ⌘C 剪贴板快照回退（不阻塞主线程）
        if envelope.selectedText == nil,
           allowClipboardFallback,
           NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier {
            switch await captureSelectionViaClipboardFallback() {
            case .files(let urls):
                envelope.attachments = urls.map { url in
                    let kind = MediaFileClassifier.kind(for: url)
                    return ContextAttachment(
                        kind: kind,
                        displayName: url.lastPathComponent,
                        pathOrURL: url.path
                    )
                }
            case .image(let pngData):
                let tempURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("selection-\(UUID().uuidString.prefix(6)).png")
                if (try? pngData.write(to: tempURL, options: .atomic)) != nil {
                    envelope.attachments = [
                        ContextAttachment(
                            kind: .image,
                            displayName: L("选中的图片", "Selected Image"),
                            pathOrURL: tempURL.path,
                            isTemporary: true
                        )
                    ]
                }
            case .text(let text):
                envelope.selectedText = text
            case .none:
                break
            }
        }

        return envelope
    }

    // MARK: - 后台线程多路 AX 读取

    private nonisolated static func makeAppElement(pid: pid_t) -> AXUIElement {
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, axMessagingTimeout)
        AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        return appElement
    }

    private nonisolated static func readSelectionViaAX(pid: pid_t) -> AXReadOutcome {
        let appElement = makeAppElement(pid: pid)
        let windowTitle: String? = copyAXElement(appElement, attribute: kAXFocusedWindowAttribute as CFString)
            .flatMap { copyAXString($0, attribute: kAXTitleAttribute as CFString) }

        let focused = copyAXElement(appElement, attribute: kAXFocusedUIElementAttribute as CFString)
            ?? copyAXElement(AXUIElementCreateSystemWide(), attribute: kAXFocusedUIElementAttribute as CFString)

        guard let focused else {
            return .empty(windowTitle: windowTitle)
        }
        AXUIElementSetMessagingTimeout(focused, axMessagingTimeout)

        // 密码框绝不触发划词浮条或剪贴板回退
        if copyAXString(focused, attribute: kAXRoleAttribute as CFString) == "AXSecureTextField" {
            return .blocked
        }

        if let text = extractSelectedText(from: focused) {
            return .text(text, windowTitle: windowTitle)
        }
        return .empty(windowTitle: windowTitle)
    }

    /// 依次尝试标准 AXSelectedText、WebKit/Chromium TextMarkerRange、编辑器 SelectedTextRange
    private nonisolated static func extractSelectedText(from element: AXUIElement) -> String? {
        if let direct = copyAXString(element, attribute: kAXSelectedTextAttribute as CFString),
           !direct.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return direct
        }

        // Safari / WebKit / Chromium 网页选区常通过 TextMarkerRange 暴露
        var markerRange: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, selectedTextMarkerRangeAttribute as CFString, &markerRange) == .success,
           let markerRange {
            var markerText: CFTypeRef?
            if AXUIElementCopyParameterizedAttributeValue(
                element,
                stringForTextMarkerRangeAttribute as CFString,
                markerRange,
                &markerText
            ) == .success,
               let text = markerText as? String,
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return text
            }
        }

        // 部分原生编辑器通过 SelectedTextRange + StringForRange 暴露
        var textRange: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &textRange) == .success,
           let textRange {
            var rangeText: CFTypeRef?
            if AXUIElementCopyParameterizedAttributeValue(
                element,
                kAXStringForRangeParameterizedAttribute as CFString,
                textRange,
                &rangeText
            ) == .success,
               let text = rangeText as? String,
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return text
            }
        }

        return nil
    }

    // MARK: - 菜单栏「拷贝」可用性门控回退（供终端 / Electron / 非原生控件使用）

    /// `AXUIElement` 为 CoreFoundation 线程安全句柄，用于跨并发域回传菜单项
    private struct AXElementBox: @unchecked Sendable {
        let element: AXUIElement
    }

    /// 仅当目标应用菜单栏「拷贝」处于启用状态时执行无感复制，彻底避免拖拽空白区/滚动条产生误触或系统提示音
    private func captureTextViaEnabledCopyMenu(pid: pid_t) async -> String? {
        let copyBox: AXElementBox? = await Task.detached(priority: .userInitiated) {
            let appElement = Self.makeAppElement(pid: pid)
            return Self.findEnabledCopyMenuItem(in: appElement).map(AXElementBox.init)
        }.value

        guard let copyItem = copyBox?.element,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            return nil
        }

        let pasteboard = NSPasteboard.general
        let previousChangeCount = pasteboard.changeCount
        let savedItems = snapshotPasteboard(pasteboard)

        // 先尝试对「拷贝」菜单项直接执行 AXPress（不注入键盘事件）
        _ = AXUIElementPerformAction(copyItem, kAXPressAction as CFString)
        var changed = await waitForPasteboardChange(
            pasteboard: pasteboard,
            previousChangeCount: previousChangeCount,
            timeoutMillis: Self.menuCopyTimeoutMillis
        )

        // 部分 Electron / 终端应用的菜单项忽略 AXPress，确认前台未切换后补发一次 ⌘C
        if !changed, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
            postCommandC()
            changed = await waitForPasteboardChange(
                pasteboard: pasteboard,
                previousChangeCount: previousChangeCount,
                timeoutMillis: Self.shortcutCopyTimeoutMillis
            )
        }

        guard changed else { return nil }

        // 拒绝文件 URL 载荷（避免在文件列表里误把文件名当划词文本），只接收非空纯文本
        let extractedText: String?
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            extractedText = nil
        } else if let text = pasteboard.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty {
            extractedText = text
        } else {
            extractedText = nil
        }

        restorePasteboard(pasteboard, items: savedItems)
        return extractedText
    }

    private nonisolated static func findEnabledCopyMenuItem(in appElement: AXUIElement) -> AXUIElement? {
        guard let menuBar = copyAXElement(appElement, attribute: kAXMenuBarAttribute as CFString),
              let children = copyAXChildren(menuBar),
              !children.isEmpty else {
            return nil
        }
        // 从第 4 个菜单（通常是「编辑」）开始向两侧交替扩展搜索
        let start = min(editMenuPreferredIndex, children.count - 1)
        var orderedIndices: [Int] = [start]
        var offset = 1
        while start - offset >= 0 || start + offset < children.count {
            if start - offset >= 0 { orderedIndices.append(start - offset) }
            if start + offset < children.count { orderedIndices.append(start + offset) }
            offset += 1
        }
        for index in orderedIndices {
            if let found = findCopyMenuItem(in: children[index], depth: 0) {
                return isAXEnabled(found) ? found : nil
            }
        }
        return nil
    }

    private nonisolated static func findCopyMenuItem(in element: AXUIElement, depth: Int) -> AXUIElement? {
        guard depth <= maxMenuSearchDepth else { return nil }
        if isCopyMenuItem(element) {
            return element
        }
        guard let children = copyAXChildren(element) else { return nil }
        for child in children {
            if let match = findCopyMenuItem(in: child, depth: depth + 1) {
                return match
            }
        }
        return nil
    }

    private nonisolated static func isCopyMenuItem(_ element: AXUIElement) -> Bool {
        if copyAXString(element, attribute: kAXIdentifierAttribute as CFString) == "copy:" {
            return true
        }
        guard let cmdChar = copyAXString(element, attribute: kAXMenuItemCmdCharAttribute as CFString),
              cmdChar.caseInsensitiveCompare("C") == .orderedSame else {
            return false
        }
        let modifiers = copyAXInt(element, attribute: kAXMenuItemCmdModifiersAttribute as CFString) ?? commandOnlyMenuModifier
        return modifiers == commandOnlyMenuModifier
    }

    private nonisolated static func isAXEnabled(_ element: AXUIElement) -> Bool {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, kAXEnabledAttribute as CFString, &value)
        guard err == .success, let boolVal = value as? Bool else { return false }
        return boolVal
    }

    // MARK: - 剪贴板快照与快捷回退

    private enum ClipboardFallbackPayload {
        case files([URL])
        case image(Data)
        case text(String)
        case none
    }

    /// 异步无感剪贴板快照回退：保存原剪贴板 → 发送 ⌘C → 异步等待 → 优先识别文件/图片再回退纯文本 → 立即还原原剪贴板
    private func captureSelectionViaClipboardFallback() async -> ClipboardFallbackPayload {
        let pasteboard = NSPasteboard.general
        let previousChangeCount = pasteboard.changeCount
        let savedItems = snapshotPasteboard(pasteboard)

        postCommandC()
        try? await Task.sleep(for: .milliseconds(Self.clipboardFallbackDelayMillis))

        guard pasteboard.changeCount != previousChangeCount else {
            return .none
        }

        // 1. 优先识别访达等应用选中的本地文件（访达复制文件时会同时写入 fileURL 和文件名 string，绝不能误判为纯文本！）
        let payload: ClipboardFallbackPayload
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            payload = .files(urls)
        } else if let text = pasteboard.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty {
            payload = .text(text)
        } else if let image = NSImage(pasteboard: pasteboard),
                  let tiff = image.tiffRepresentation,
                  let rep = NSBitmapImageRep(data: tiff),
                  let pngData = rep.representation(using: .png, properties: [:]) {
            payload = .image(pngData)
        } else {
            payload = .none
        }

        restorePasteboard(pasteboard, items: savedItems)
        return payload
    }

    private func waitForPasteboardChange(
        pasteboard: NSPasteboard,
        previousChangeCount: Int,
        timeoutMillis: UInt64
    ) async -> Bool {
        let deadline = ContinuousClock.now + .milliseconds(timeoutMillis)
        while ContinuousClock.now < deadline {
            if pasteboard.changeCount != previousChangeCount {
                return true
            }
            try? await Task.sleep(for: .milliseconds(Self.pasteboardPollIntervalMillis))
            if Task.isCancelled { return false }
        }
        return pasteboard.changeCount != previousChangeCount
    }

    private func postCommandC() {
        let src = CGEventSource(stateID: .hidSystemState)
        let keyDown = CGEvent(keyboardEventSource: src, virtualKey: Self.keyCodeC, keyDown: true)
        keyDown?.flags = .maskCommand
        let keyUp = CGEvent(keyboardEventSource: src, virtualKey: Self.keyCodeC, keyDown: false)
        keyUp?.flags = .maskCommand
        keyDown?.post(tap: .cghidEventTap)
        keyUp?.post(tap: .cghidEventTap)
    }

    private func snapshotPasteboard(_ pasteboard: NSPasteboard) -> [[NSPasteboard.PasteboardType: Data]] {
        (pasteboard.pasteboardItems ?? []).map { item in
            var dict: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) {
                    dict[type] = data
                }
            }
            return dict
        }
    }

    private func restorePasteboard(_ pasteboard: NSPasteboard, items savedItems: [[NSPasteboard.PasteboardType: Data]]) {
        pasteboard.clearContents()
        guard !savedItems.isEmpty else { return }
        let restoredObjects: [NSPasteboardItem] = savedItems.map { dict in
            let item = NSPasteboardItem()
            for (type, data) in dict {
                item.setData(data, forType: type)
            }
            return item
        }
        pasteboard.writeObjects(restoredObjects)
    }

    // MARK: - AX 属性读取辅助

    private nonisolated static func copyAXElement(_ element: AXUIElement, attribute: CFString) -> AXUIElement? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute, &value)
        guard err == .success, let value else { return nil }
        return (value as! AXUIElement)
    }

    private nonisolated static func copyAXChildren(_ element: AXUIElement) -> [AXUIElement]? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value)
        guard err == .success, let array = value as? [AXUIElement] else { return nil }
        return array
    }

    private nonisolated static func copyAXString(_ element: AXUIElement, attribute: CFString) -> String? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute, &value)
        guard err == .success else { return nil }
        return value as? String
    }

    private nonisolated static func copyAXInt(_ element: AXUIElement, attribute: CFString) -> Int? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute, &value)
        guard err == .success, let number = value as? NSNumber else { return nil }
        return number.intValue
    }
}
