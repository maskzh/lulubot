import AppKit
import ApplicationServices
import AgentBotCore
import Foundation

/// 精简版系统选区采集器：专注读取当前前台 App 选中的文字（AXSelectedText + 非阻塞无感 ⌘C 回退）
@MainActor
final class AccessibilityCapturer {
    /// 剪贴板回退抓取选区的等待时长（毫秒，兼顾响应速度与 Electron 复制耗时）
    private static let clipboardFallbackDelayMillis: UInt64 = 65
    /// 模拟复制键虚拟键码（'c'）
    private static let keyCodeC: CGKeyCode = 8
    /// 单次 AX 跨进程调用超时（秒），防止目标 App 无响应时卡住主线程
    private static let axMessagingTimeout: Float = 0.25

    /// 检查（并可选弹窗引导）系统辅助功能权限
    static func isAccessibilityTrusted(prompt: Bool = false) -> Bool {
        let key = "AXTrustedCheckOptionPrompt" as CFString
        let options = [key: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    /// 创建带调用超时的 App AX 元素，并唤醒 Electron / Chromium 的无障碍树
    private func makeAppElement(for app: NSRunningApplication) -> AXUIElement {
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, Self.axMessagingTimeout)
        AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        return appElement
    }

    /// 异步采集目标 App 的选中文本（优先 AXSelectedText，失败时用非阻塞无感 ⌘C 剪贴板快照回退）
    func captureSelection(for app: NSRunningApplication, allowClipboardFallback: Bool = true) async -> ContextEnvelope {
        var envelope = ContextEnvelope(
            capturedAt: Date(),
            appName: app.localizedName,
            bundleIdentifier: app.bundleIdentifier
        )

        guard Self.isAccessibilityTrusted(prompt: false) else {
            return envelope
        }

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

        // 当 Electron / WebView / PDF / 访达 不暴露 AXSelectedText 时，采用异步无感 ⌘C 剪贴板快照回退（不阻塞主线程）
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

        return payload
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
}
