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
        if current?.processIdentifier != ProcessInfo.processInfo.processIdentifier {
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
                if app.processIdentifier != ProcessInfo.processInfo.processIdentifier {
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
        if let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            lastExternalApp = front
            return front
        }
        return lastExternalApp
    }

    /// 瞬时采集 L1 上下文
    func captureImmediateL1() -> ContextEnvelope {
        guard let target = resolveTargetApp() else {
            return ContextEnvelope()
        }
        return axCapturer.captureL1(for: target)
    }

    /// 按需补充 L2 AX 语义树
    func captureAXTreeForCurrentTarget() -> String? {
        guard let target = resolveTargetApp() else { return nil }
        return axCapturer.captureAXTree(for: target)
    }

    /// 按需补充 L3 窗口截图
    func captureScreenshotForCurrentTarget() async -> String? {
        guard let target = resolveTargetApp() else { return nil }
        return await ScreenCapturer.captureWindowPNG(for: target.processIdentifier)
    }
}
