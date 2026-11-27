import AppKit
import BotDockCore
import Foundation

/// 统一编排 L1/L2/L3 系统上下文采集，并追踪“上一个非 BotDock 前台应用”
@MainActor
final class ContextCaptureService {
    private let axCapturer = AccessibilityCapturer()
    private(set) var lastExternalApp: NSRunningApplication?
    private nonisolated(unsafe) var observer: NSObjectProtocol?

    init() {
        let current = NSWorkspace.shared.frontmostApplication
        if let current, Self.isCaptureCandidate(current) {
            self.lastExternalApp = current
        }
        self.observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
                return
            }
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

    /// 获取采集目标应用（优先当前前台非 BotDock 应用，否则回退到最近一次外部应用）
    func resolveTargetApp() -> NSRunningApplication? {
        if let front = NSWorkspace.shared.frontmostApplication, Self.isCaptureCandidate(front) {
            lastExternalApp = front
            return front
        }
        return lastExternalApp
    }

    /// 只把普通前台 App 作为采集目标（排除 BotDock 自身与 loginwindow 等系统/后台进程）
    private nonisolated static func isCaptureCandidate(_ app: NSRunningApplication) -> Bool {
        app.processIdentifier != ProcessInfo.processInfo.processIdentifier && app.activationPolicy == .regular
    }

    /// 按已开启的功能开关瞬时采集 L1 上下文
    func captureImmediateL1(features: EffectiveFeatures) -> ContextEnvelope {
        guard let target = resolveTargetApp() else {
            return ContextEnvelope()
        }
        var envelope = axCapturer.captureL1(
            for: target,
            allowClipboardFallback: features.clipboardFallback.isActive
        )
        if !features.selectionCapture.isActive {
            envelope.selectedText = nil
        }
        if !features.browserURL.isActive {
            envelope.browserURL = nil
        }
        if !features.finderFiles.isActive {
            envelope.selectedFilePaths = []
        }
        return envelope
    }

    /// 按需补充 L2 AX 语义树
    func captureAXTreeForCurrentTarget() -> String? {
        guard let target = resolveTargetApp() else { return nil }
        return axCapturer.captureAXTree(for: target)
    }

    /// 按需补充 L3 窗口截图并执行 OCR（按功能开关决定 DeepSeek OCR / Apple Vision）
    func captureScreenshotForCurrentTarget(
        deepSeekConfig: DeepSeekToolsConfig,
        features: EffectiveFeatures
    ) async -> (path: String, ocrText: String?)? {
        guard let target = resolveTargetApp(),
              let path = await ScreenCapturer.captureWindowPNG(for: target.processIdentifier) else {
            return nil
        }
        let ocr = await recognizeOCRWithFallback(imagePath: path, deepSeekConfig: deepSeekConfig, features: features)
        return (path, ocr)
    }

    /// 交互式框选截图并执行 OCR（按功能开关决定 DeepSeek OCR / Apple Vision）
    func captureInteractiveRegionWithOCR(
        deepSeekConfig: DeepSeekToolsConfig,
        features: EffectiveFeatures
    ) async -> (path: String, ocrText: String?)? {
        guard let path = await ScreenCapturer.captureInteractiveRegionPNG() else {
            return nil
        }
        let ocr = await recognizeOCRWithFallback(imagePath: path, deepSeekConfig: deepSeekConfig, features: features)
        return (path, ocr)
    }

    /// 优先调用 DeepSeek /v1/tools/ocr，未启用或失败时按开关回退 Apple Vision 本地离线 OCR
    func recognizeOCRWithFallback(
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
        return await VisionOCR.recognizeText(fromImageAt: imagePath)
    }
}
