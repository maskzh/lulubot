import AppKit
import ApplicationServices
import BotDockCore
import Foundation

/// 基于 macOS Accessibility API (AXUIElement) 与 AppleScript 的系统界面上下文采集器
@MainActor
final class AccessibilityCapturer {
    /// AX 语义树遍历最大深度（避免深层 Electron DOM 耗时过长）
    private static let maxAXTreeDepth = 10
    /// AX 语义树最大有效输出节点数
    private static let maxAXNodeCount = 240
    /// 单节点文本最大截断长度
    private static let maxNodeTextLength = 200
    /// 剪贴板回退抓取选区的等待时长（微秒，60ms 兼顾响应速度与 Electron 复制耗时）
    private static let clipboardFallbackDelayMicros: useconds_t = 60_000
    /// 模拟复制键虚拟键码（'c'）
    private static let keyCodeC: CGKeyCode = 8
    /// 单次 AX 跨进程调用超时（秒），防止目标 App 无响应时卡住 BotDock 主线程
    private static let axMessagingTimeout: Float = 0.25

    /// 检查（并可选弹窗引导）系统辅助功能权限
    static func isAccessibilityTrusted(prompt: Bool = false) -> Bool {
        let key = "AXTrustedCheckOptionPrompt" as CFString
        let options = [key: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    /// 创建带调用超时的 App AX 元素，并唤醒 Electron / Chromium 的无障碍树
    /// 不设置 AXEnhancedUserInterface：它会干扰目标 App 的窗口动画与窗口管理器
    private func makeAppElement(for app: NSRunningApplication) -> AXUIElement {
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, Self.axMessagingTimeout)
        AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        return appElement
    }

    /// 采集 L1 轻量上下文（App、窗口标题、选中文本、浏览器 URL、Finder 选中文件）
    func captureL1(for app: NSRunningApplication, allowClipboardFallback: Bool = true) -> ContextEnvelope {
        var envelope = ContextEnvelope(
            capturedAt: Date(),
            appName: app.localizedName,
            bundleIdentifier: app.bundleIdentifier
        )

        if Self.isAccessibilityTrusted(prompt: false) {
            let appElement = makeAppElement(for: app)

            if let window = copyAXElement(appElement, attribute: kAXFocusedWindowAttribute as CFString) {
                envelope.windowTitle = copyAXString(window, attribute: kAXTitleAttribute as CFString)
            }
            if let focused = copyAXElement(appElement, attribute: kAXFocusedUIElementAttribute as CFString) {
                let selected = copyAXString(focused, attribute: kAXSelectedTextAttribute as CFString)
                if let selected, !selected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    envelope.selectedText = selected
                }
            }

            // 当 Electron / WebView / PDF 不暴露 AXSelectedText 时，采用无感 ⌘C 剪贴板快照回退
            if envelope.selectedText == nil,
               allowClipboardFallback,
               NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier {
                envelope.selectedText = captureSelectionViaClipboardFallback()
            }
        }

        if let bundleId = app.bundleIdentifier {
            if let url = captureBrowserURL(bundleId: bundleId) {
                envelope.browserURL = url
            }
            if bundleId == "com.apple.finder" {
                envelope.selectedFilePaths = captureFinderSelectedPaths()
            }
        }

        return envelope
    }

    /// 采集 L2 前台窗口裁剪版 AX 语义树（Markdown 缩进格式）
    func captureAXTree(for app: NSRunningApplication) -> String? {
        guard Self.isAccessibilityTrusted(prompt: false) else { return nil }
        let appElement = makeAppElement(for: app)
        guard let window = copyAXElement(appElement, attribute: kAXFocusedWindowAttribute as CFString) else {
            return nil
        }

        var lines: [String] = []
        var visitedCount = 0
        collectAXLines(element: window, depth: 0, lines: &lines, visitedCount: &visitedCount)
        guard !lines.isEmpty else { return nil }
        return lines.joined(separator: "\n")
    }

    /// 无感剪贴板快照回退：保存原剪贴板 → 发送 ⌘C → 读取选区文本 → 立即还原原剪贴板
    private func captureSelectionViaClipboardFallback() -> String? {
        let pasteboard = NSPasteboard.general
        let previousChangeCount = pasteboard.changeCount
        let savedItems: [[NSPasteboard.PasteboardType: Data]] = (pasteboard.pasteboardItems ?? []).map { item in
            var dict: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) {
                    dict[type] = data
                }
            }
            return dict
        }

        let src = CGEventSource(stateID: .hidSystemState)
        let keyDown = CGEvent(keyboardEventSource: src, virtualKey: Self.keyCodeC, keyDown: true)
        keyDown?.flags = .maskCommand
        let keyUp = CGEvent(keyboardEventSource: src, virtualKey: Self.keyCodeC, keyDown: false)
        keyUp?.flags = .maskCommand
        keyDown?.post(tap: .cghidEventTap)
        keyUp?.post(tap: .cghidEventTap)

        usleep(Self.clipboardFallbackDelayMicros)

        guard pasteboard.changeCount != previousChangeCount else {
            return nil
        }
        let copiedText = pasteboard.string(forType: .string)?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // 立即还原用户原来的剪贴板内容
        pasteboard.clearContents()
        if !savedItems.isEmpty {
            let restoredObjects: [NSPasteboardItem] = savedItems.map { dict in
                let item = NSPasteboardItem()
                for (type, data) in dict {
                    item.setData(data, forType: type)
                }
                return item
            }
            pasteboard.writeObjects(restoredObjects)
        }

        guard let copiedText, !copiedText.isEmpty else { return nil }
        return copiedText
    }

    // MARK: - AX 遍历与裁剪

    private func collectAXLines(
        element: AXUIElement,
        depth: Int,
        lines: inout [String],
        visitedCount: inout Int
    ) {
        guard depth <= Self.maxAXTreeDepth, visitedCount < Self.maxAXNodeCount else { return }

        let role = copyAXString(element, attribute: kAXRoleAttribute as CFString) ?? ""
        let title = copyAXString(element, attribute: kAXTitleAttribute as CFString)
        let desc = copyAXString(element, attribute: kAXDescriptionAttribute as CFString)
        let value = copyAXString(element, attribute: kAXValueAttribute as CFString)

        let parts = [title, desc, value]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let uniqueText = Array(NSOrderedSet(array: parts).compactMap { $0 as? String })
            .joined(separator: " | ")

        if !uniqueText.isEmpty {
            let truncated = uniqueText.count > Self.maxNodeTextLength
                ? String(uniqueText.prefix(Self.maxNodeTextLength)) + "…"
                : uniqueText
            let indent = String(repeating: "  ", count: min(depth, 6))
            let cleanRole = role.replacingOccurrences(of: "AX", with: "")
            lines.append("\(indent)- [\(cleanRole)] \(truncated)")
            visitedCount += 1
        }

        var childrenRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef)
        guard err == .success, let children = childrenRef as? [AXUIElement] else { return }
        for child in children {
            if visitedCount >= Self.maxAXNodeCount { break }
            collectAXLines(element: child, depth: depth + 1, lines: &lines, visitedCount: &visitedCount)
        }
    }

    private func copyAXElement(_ element: AXUIElement, attribute: CFString) -> AXUIElement? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute, &value)
        guard err == .success, let value else { return nil }
        return (value as! AXUIElement)
    }

    private func copyAXString(_ element: AXUIElement, attribute: CFString) -> String? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute, &value)
        guard err == .success else { return nil }
        return value as? String
    }

    // MARK: - 浏览器与 Finder 增强采集

    private func captureBrowserURL(bundleId: String) -> String? {
        let scriptSource: String?
        switch bundleId {
        case "com.apple.Safari":
            scriptSource = #"tell application "Safari" to if (count of windows) > 0 then return URL of current tab of front window"#
        case "com.google.Chrome":
            scriptSource = #"tell application "Google Chrome" to if (count of windows) > 0 then return URL of active tab of front window"#
        case "company.thebrowser.Browser":
            scriptSource = #"tell application "Arc" to if (count of windows) > 0 then return URL of active tab of front window"#
        case "com.microsoft.edgemac":
            scriptSource = #"tell application "Microsoft Edge" to if (count of windows) > 0 then return URL of active tab of front window"#
        case "com.brave.Browser":
            scriptSource = #"tell application "Brave Browser" to if (count of windows) > 0 then return URL of active tab of front window"#
        default:
            scriptSource = nil
        }

        // 未获自动化授权时直接跳过，避免在呼出浮层时弹出系统授权框阻塞界面
        guard let source = scriptSource,
              PermissionCenter.canAutomate(bundleId: bundleId),
              let script = NSAppleScript(source: source) else {
            return nil
        }
        var errorDict: NSDictionary?
        let result = script.executeAndReturnError(&errorDict)
        return result.stringValue
    }

    private func captureFinderSelectedPaths() -> [String] {
        let source = """
        tell application "Finder"
            set sel to selection as alias list
            set outPaths to {}
            repeat with itemRef in sel
                set end of outPaths to POSIX path of itemRef
            end repeat
            return outPaths
        end tell
        """
        guard PermissionCenter.canAutomate(bundleId: "com.apple.finder"),
              let script = NSAppleScript(source: source) else { return [] }
        var errorDict: NSDictionary?
        let descriptor = script.executeAndReturnError(&errorDict)
        guard descriptor.numberOfItems > 0 else { return [] }
        var paths: [String] = []
        for idx in 1...descriptor.numberOfItems {
            if let path = descriptor.atIndex(idx)?.stringValue {
                paths.append(path)
            }
        }
        return paths
    }
}
