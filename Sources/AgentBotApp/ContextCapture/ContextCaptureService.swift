import AppKit
import AgentBotCore
import Foundation
import Vision

/// 统一负责桌面上下文输入与回写：
/// 1. 选区采集（AX + 无感 ⌘C 回退）
/// 2. 交互式框选截图 + OCR（DeepSeek 优先，Apple Vision 本地兜底）
/// 3. 剪贴板与拖放文件解析
/// 4. 结果粘贴回原窗口 & 打开终端接管会话
@MainActor
final class ContextCaptureService {
    private static let recognitionLanguages = ["zh-Hans", "en-US"]
    private static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "webp", "gif", "heic", "tiff"]

    private let axCapturer = AccessibilityCapturer()
    private(set) var lastExternalApp: NSRunningApplication?
    private nonisolated(unsafe) var observer: NSObjectProtocol?

    init() {
        if let current = NSWorkspace.shared.frontmostApplication, Self.isCaptureCandidate(current) {
            self.lastExternalApp = current
        }
        self.observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            Task { @MainActor [weak self] in
                if Self.isCaptureCandidate(app) {
                    self?.lastExternalApp = app
                }
            }
        }
    }

    deinit {
        if let observer {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
    }

    private nonisolated static func isCaptureCandidate(_ app: NSRunningApplication) -> Bool {
        app.processIdentifier != ProcessInfo.processInfo.processIdentifier && app.activationPolicy == .regular
    }

    func resolveTargetApp() -> NSRunningApplication? {
        if let front = NSWorkspace.shared.frontmostApplication, Self.isCaptureCandidate(front) {
            lastExternalApp = front
            return front
        }
        return lastExternalApp
    }

    // MARK: - 1. 选中文字

    func captureSelection(features: EffectiveFeatures) async -> ContextEnvelope {
        guard let target = resolveTargetApp(), features.selectionCapture.isActive else {
            return ContextEnvelope()
        }
        return await axCapturer.captureSelection(
            for: target,
            allowClipboardFallback: features.clipboardFallback.isActive
        )
    }

    // MARK: - 2. 框选截图 + OCR

    func captureInteractiveRegionWithOCR(
        deepSeekConfig: DeepSeekToolsConfig,
        features: EffectiveFeatures
    ) async -> (path: String, ocrText: String?)? {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentbot-region-\(UUID().uuidString.prefix(8)).png")
        do {
            try await ProcessRunner.runAsync(
                executable: "/usr/sbin/screencapture",
                arguments: ["-i", "-x", tempURL.path],
                timeout: 120
            )
        } catch {
            return nil
        }
        guard FileManager.default.fileExists(atPath: tempURL.path) else { return nil }
        let ocr = await recognizeOCR(imagePath: tempURL.path, deepSeekConfig: deepSeekConfig, features: features)
        return (tempURL.path, ocr)
    }

    func recognizeOCR(
        imagePath: String,
        deepSeekConfig: DeepSeekToolsConfig,
        features: EffectiveFeatures
    ) async -> String? {
        if features.deepSeekOCR.isActive, deepSeekConfig.isConfigured {
            let client = DeepSeekToolsClient(config: deepSeekConfig)
            if let text = try? await client.recognizeOCR(fileURL: URL(fileURLWithPath: imagePath)),
               !text.isEmpty {
                return text
            }
        }
        guard features.localVisionOCR.isActive else { return nil }
        let imageURL = URL(fileURLWithPath: imagePath)
        let langs = Self.recognitionLanguages
        return await Task.detached(priority: .userInitiated) {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.recognitionLanguages = langs
            request.usesLanguageCorrection = true
            let handler = VNImageRequestHandler(url: imageURL, options: [:])
            try? handler.perform([request])
            let joined = (request.results ?? [])
                .compactMap { $0.topCandidates(1).first?.string }
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return joined.isEmpty ? nil : joined
        }.value
    }

    // MARK: - 3. 剪贴板与拖放文件解析

    enum ClipboardReadResult {
        case items([ContextAttachment], imagePathForOCR: String?)
        case empty
        case failure(String)
    }

    func readClipboard(includePlainText: Bool) -> ClipboardReadResult {
        let pb = NSPasteboard.general

        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            return .items(attachments(from: urls), imagePathForOCR: nil)
        }

        if let image = NSImage(pasteboard: pb),
           let tiff = image.tiffRepresentation,
           let rep = NSBitmapImageRep(data: tiff),
           let pngData = rep.representation(using: .png, properties: [:]) {
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("clipboard-\(UUID().uuidString.prefix(6)).png")
            do {
                try pngData.write(to: tempURL, options: .atomic)
                let item = ContextAttachment(
                    kind: .image,
                    displayName: "剪贴板图片",
                    pathOrURL: tempURL.path,
                    isTemporary: true
                )
                return .items([item], imagePathForOCR: tempURL.path)
            } catch {
                return .failure("保存剪贴板图片失败：\(error.localizedDescription)")
            }
        }

        if includePlainText,
           let raw = pb.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("clipboard-\(UUID().uuidString.prefix(6)).txt")
            do {
                try raw.write(to: tempURL, atomically: true, encoding: .utf8)
                let item = ContextAttachment(
                    kind: .file,
                    displayName: "剪贴板文字 (\(raw.count)字)",
                    pathOrURL: tempURL.path,
                    isTemporary: true
                )
                return .items([item], imagePathForOCR: nil)
            } catch {
                return .failure("读取剪贴板文字失败：\(error.localizedDescription)")
            }
        }

        return .empty
    }

    func attachments(from urls: [URL]) -> [ContextAttachment] {
        urls.map { url in
            if url.isFileURL {
                let kind: ContextAttachment.Kind = Self.imageExtensions.contains(url.pathExtension.lowercased()) ? .image : .file
                return ContextAttachment(kind: kind, displayName: url.lastPathComponent, pathOrURL: url.path)
            }
            return ContextAttachment(kind: .url, displayName: url.host ?? url.absoluteString, pathOrURL: url.absoluteString)
        }
    }

    // MARK: - 4. 系统输出动作（复制 / 粘贴回原窗口 / 打开终端）

    func copyText(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    func pasteBackToLastApp(_ text: String) {
        copyText(text)
        guard let target = lastExternalApp else { return }
        target.activate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            let src = CGEventSource(stateID: .hidSystemState)
            for isDown in [true, false] {
                let evt = CGEvent(keyboardEventSource: src, virtualKey: 9, keyDown: isDown) // 'v'
                evt?.flags = .maskCommand
                evt?.post(tap: .cghidEventTap)
            }
        }
    }

    func openTerminal(running command: String) {
        let escaped = command.replacingOccurrences(of: "\"", with: "\\\"")
        let script = """
        tell application "Terminal"
            activate
            do script "\(escaped)"
        end tell
        """
        var err: NSDictionary?
        NSAppleScript(source: script)?.executeAndReturnError(&err)
    }
}
