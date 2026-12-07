import AppKit
import LuluBotCore
import Foundation

/// 统一负责桌面上下文输入与终端接管：
/// 1. 选区采集（AX + 无感 ⌘C 回退）
/// 2. 交互式框选截图
/// 3. 剪贴板与拖放文件解析
/// 4. 打开系统终端接管 herdr 会话
@MainActor
final class ContextCaptureService {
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

    /// 划词浮条专用选区读取：优先多路 AX 无侵入读取，AX 为空时按开关走「拷贝菜单启用门控」的无感快照回退
    func captureSelectionForPopup(for app: NSRunningApplication, allowClipboardFallback: Bool) async -> ContextEnvelope? {
        guard Self.isCaptureCandidate(app),
              !SelectionCapturePolicy.shouldIgnoreBundle(app.bundleIdentifier) else {
            return nil
        }
        return await axCapturer.captureSelectionForPopup(
            for: app,
            allowClipboardFallback: allowClipboardFallback
        )
    }

    // MARK: - 2. 框选截图（图片直接交给 Agent）

    func captureInteractiveRegion() async -> String? {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("lulubot-region-\(UUID().uuidString.prefix(8)).png")
        do {
            try await ProcessRunner.runAsync(
                executable: "/usr/sbin/screencapture",
                arguments: ["-i", "-x", tempURL.path],
                timeout: 120
            )
        } catch {
            return nil
        }
        return FileManager.default.fileExists(atPath: tempURL.path) ? tempURL.path : nil
    }

    // MARK: - 3. 剪贴板与拖放文件解析

    enum ClipboardReadResult {
        case items([ContextAttachment])
        case empty
        case failure(String)
    }

    func readClipboard(includePlainText: Bool) -> ClipboardReadResult {
        let pb = NSPasteboard.general

        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            return .items(attachments(from: urls))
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
                    displayName: L("剪贴板图片", "Clipboard Image"),
                    pathOrURL: tempURL.path,
                    isTemporary: true
                )
                return .items([item])
            } catch {
                return .failure(L("保存剪贴板图片失败：\(error.localizedDescription)", "Failed to save clipboard image: \(error.localizedDescription)"))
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
                    displayName: L("剪贴板文字 (\(raw.count)字)", "Clipboard Text (\(raw.count) chars)"),
                    pathOrURL: tempURL.path,
                    isTemporary: true
                )
                return .items([item])
            } catch {
                return .failure(L("读取剪贴板文字失败：\(error.localizedDescription)", "Failed to read clipboard text: \(error.localizedDescription)"))
            }
        }

        return .empty
    }

    func attachments(from urls: [URL]) -> [ContextAttachment] {
        urls.map { url in
            if url.isFileURL {
                let kind = MediaFileClassifier.kind(forPath: url.path)
                return ContextAttachment(kind: kind, displayName: url.lastPathComponent, pathOrURL: url.path)
            }
            return ContextAttachment(kind: .url, displayName: url.host ?? url.absoluteString, pathOrURL: url.absoluteString)
        }
    }

    // MARK: - 4. 打开终端接管会话

    private static func escapeAppleScriptString(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    func openTerminal(running command: String, title: String? = nil) {
        let escaped = Self.escapeAppleScriptString(command)
        let titleClause: String
        if let title, !title.isEmpty {
            let escapedTitle = Self.escapeAppleScriptString(title)
            titleClause = """
                try
                    set title displays custom title of targetTab to true
                    set custom title of targetTab to "\(escapedTitle)"
                end try
            """
        } else {
            titleClause = ""
        }
        // Terminal 未运行时 activate 会自动打开 1 个空白窗口，复用它避免出现 2 个窗口；
        // 已运行时先 do script 再 activate，避免 0 窗口状态下 activate 先建空白窗。
        // 将 herdr-core / hc 加入当前配置的 clean commands，避免关闭 attach 窗口时弹出误导性的「终止进程」确认
        // （关闭窗口仅断开观察视图，不会中断后台 herdr-core 守护进程与 Bot）。
        let script = """
        set wasRunning to application "Terminal" is running
        tell application "Terminal"
            if not wasRunning then
                activate
                repeat 8 times
                    if (count of windows) > 0 then exit repeat
                    delay 0.05
                end repeat
                if (count of windows) > 0 then
                    set targetTab to do script "\(escaped)" in front window
                else
                    set targetTab to do script "\(escaped)"
                end if
            else
                set targetTab to do script "\(escaped)"
                activate
            end if
            try
                set tabProfile to current settings of targetTab
                set cleanList to clean commands of tabProfile
                if cleanList does not contain "herdr-core" then
                    set cleanList to cleanList & {"herdr-core"}
                end if
                if cleanList does not contain "hc" then
                    set cleanList to cleanList & {"hc"}
                end if
                set clean commands of tabProfile to cleanList
            end try
        \(titleClause)
        end tell
        """
        var err: NSDictionary?
        NSAppleScript(source: script)?.executeAndReturnError(&err)
    }
}
