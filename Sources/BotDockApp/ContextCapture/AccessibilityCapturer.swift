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

    /// 检查（并可选弹窗引导）系统辅助功能权限
    static func isAccessibilityTrusted(prompt: Bool = false) -> Bool {
        let key = "AXTrustedCheckOptionPrompt" as CFString
        let options = [key: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    /// 采集 L1 轻量上下文（App、窗口标题、选中文本、浏览器 URL、Finder 选中文件）
    func captureL1(for app: NSRunningApplication) -> ContextEnvelope {
        var envelope = ContextEnvelope(
            capturedAt: Date(),
            appName: app.localizedName,
            bundleIdentifier: app.bundleIdentifier
        )

        if Self.isAccessibilityTrusted(prompt: false) {
            let appElement = AXUIElementCreateApplication(app.processIdentifier)
            if let window = copyAXElement(appElement, attribute: kAXFocusedWindowAttribute as CFString) {
                envelope.windowTitle = copyAXString(window, attribute: kAXTitleAttribute as CFString)
            }
            if let focused = copyAXElement(appElement, attribute: kAXFocusedUIElementAttribute as CFString) {
                let selected = copyAXString(focused, attribute: kAXSelectedTextAttribute as CFString)
                if let selected, !selected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    envelope.selectedText = selected
                }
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
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        guard let window = copyAXElement(appElement, attribute: kAXFocusedWindowAttribute as CFString) else {
            return nil
        }

        var lines: [String] = []
        var visitedCount = 0
        collectAXLines(element: window, depth: 0, lines: &lines, visitedCount: &visitedCount)
        guard !lines.isEmpty else { return nil }
        return lines.joined(separator: "\n")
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

        guard let source = scriptSource, let script = NSAppleScript(source: source) else {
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
        guard let script = NSAppleScript(source: source) else { return [] }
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
