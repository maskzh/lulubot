import AppKit
import ApplicationServices
import AVFoundation
import BotDockCore
import Observation

/// 单项权限的当前状态
enum PermissionState: Equatable {
    case granted
    case notGranted
    /// 已在系统设置中授权，但需重启 BotDock 才能生效（屏幕录制）
    case needsRelaunch
}

/// 系统权限中心：统一查询、申请、跳转系统设置，并在引导期间持续轮询状态
@MainActor
@Observable
final class PermissionCenter {
    /// 引导/设置可见期间轮询权限状态的间隔（秒）
    private static let pollInterval: TimeInterval = 1
    /// 发起申请后持续轮询的时长（秒），覆盖用户去系统设置操作再回来的时间
    private static let postRequestMonitorDuration: TimeInterval = 120
    /// 自动化权限的检查对象（Finder 常驻运行，可代表 AppleEvents 授权状态）
    private static let automationProbeBundleId = "com.apple.finder"
    /// 支持读取当前页面 URL 的浏览器
    static let browserBundleIds = [
        "com.apple.Safari", "com.google.Chrome", "company.thebrowser.Browser",
        "com.microsoft.edgemac", "com.brave.Browser"
    ]

    private(set) var states: [SystemPermission: PermissionState] = [:]
    /// 本次运行中用户点过「授权」的权限（用于识别「已勾选但未生效」并提供重置）
    private(set) var requested: Set<SystemPermission> = []
    private var requestedScreenRecording: Bool { requested.contains(.screenRecording) }
    private var timer: Timer?
    private var monitorCount = 0
    /// 某项权限从未授权变为已授权时回调（用于把引导窗口带回前台）
    var onGranted: ((SystemPermission) -> Void)?

    /// 辅助功能通知到达后二次复查的延迟（秒），避开 macOS TCC 落盘竞争
    private static let accessibilityRecheckDelay: TimeInterval = 0.35

    init() {
        refresh()
        // 辅助功能授权变化时系统会发出该分布式通知（常略早于 TCC 落盘，补一次短暂延迟复查）
        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.accessibility.api"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refresh()
                try? await Task.sleep(for: .seconds(Self.accessibilityRecheckDelay))
                self?.refresh()
            }
        }
        // 用户从系统设置切回/激活 BotDock 时立即刷新权限状态
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refresh()
                try? await Task.sleep(for: .seconds(Self.accessibilityRecheckDelay))
                self?.refresh()
            }
        }
    }

    func state(_ permission: SystemPermission) -> PermissionState {
        states[permission] ?? .notGranted
    }

    func isGranted(_ permission: SystemPermission) -> Bool {
        state(permission) == .granted
    }

    // MARK: - 轮询

    /// 引导窗口或设置页可见时开始轮询，消失时停止（引用计数）
    func beginMonitoring() {
        monitorCount += 1
        refresh()
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func endMonitoring() {
        monitorCount = max(0, monitorCount - 1)
        if monitorCount == 0 {
            timer?.invalidate()
            timer = nil
        }
    }

    func refresh() {
        var next: [SystemPermission: PermissionState] = [:]
        next[.accessibility] = AXIsProcessTrusted() ? .granted : .notGranted
        next[.screenRecording] = screenRecordingState()
        next[.microphone] = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized ? .granted : .notGranted
        next[.automation] = Self.automationStatus(bundleId: Self.automationProbeBundleId, ask: false) == noErr ? .granted : .notGranted

        for (permission, value) in next where value != .notGranted && state(permission) == .notGranted && !states.isEmpty {
            onGranted?(permission)
        }
        if next != states { states = next }
    }

    private func screenRecordingState() -> PermissionState {
        if CGPreflightScreenCaptureAccess() { return .granted }
        // 预检结果在进程内缓存，授权后需重启；已在系统 TCC 列表中勾选时提示重启
        return requestedScreenRecording && Self.isScreenRecordingListedAsAllowed() ? .needsRelaunch : .notGranted
    }

    /// 通过能否读到其他 App 的窗口标题，判断屏幕录制是否已在系统中勾选（不触发弹窗）
    private static func isScreenRecordingListedAsAllowed() -> Bool {
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        let myPid = ProcessInfo.processInfo.processIdentifier
        return windows.contains { info in
            (info[kCGWindowOwnerPID as String] as? pid_t) != myPid && info[kCGWindowName as String] as? String != nil
        }
    }

    // MARK: - 申请与跳转

    /// 申请权限：能弹系统授权框的直接弹，否则把 App 注册进列表并跳转到系统设置对应页面
    func request(_ permission: SystemPermission) {
        requested.insert(permission)
        switch permission {
        case .accessibility:
            // 带 prompt 调用会把 BotDock 注册进辅助功能列表，并弹出系统引导框
            let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
            openSystemSettings(for: .accessibility)
        case .screenRecording:
            _ = CGRequestScreenCaptureAccess()
            openSystemSettings(for: .screenRecording)
        case .microphone:
            if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                AVCaptureDevice.requestAccess(for: .audio) { _ in
                    Task { @MainActor in self.refresh() }
                }
            } else {
                openSystemSettings(for: .microphone)
            }
        case .automation:
            requestAutomation(bundleIds: [Self.automationProbeBundleId] + Self.browserBundleIds)
        }
        beginMonitoring()
        // 申请后持续轮询一段时间，直到用户回来
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.postRequestMonitorDuration) { [weak self] in self?.endMonitoring() }
    }

    /// 向正在运行的目标 App 申请 AppleEvents 授权（会阻塞直到用户选择，放到后台线程）
    func requestAutomation(bundleIds: [String]) {
        let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        let targets = bundleIds.filter(running.contains)
        Task.detached {
            var anyDenied = false
            for bundleId in targets where Self.automationStatus(bundleId: bundleId, ask: true) == OSStatus(errAEEventNotPermitted) {
                anyDenied = true
            }
            await MainActor.run {
                self.refresh()
                if anyDenied { self.openSystemSettings(for: .automation) }
            }
        }
    }

    func openSystemSettings(for permission: SystemPermission) {
        let anchor: String
        switch permission {
        case .accessibility: anchor = "Privacy_Accessibility"
        case .screenRecording: anchor = "Privacy_ScreenCapture"
        case .microphone: anchor = "Privacy_Microphone"
        case .automation: anchor = "Privacy_Automation"
        }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }

    /// 清除系统中该权限的旧授权记录后重新申请（后台执行，避免阻塞主线程）
    /// 切换签名身份后，系统设置里的旧开关对应旧签名，打开也不生效，需要先重置
    func resetAndRequest(_ permission: SystemPermission) {
        guard let bundleId = Bundle.main.bundleIdentifier else { return }
        let service: String
        switch permission {
        case .accessibility: service = "Accessibility"
        case .screenRecording: service = "ScreenCapture"
        case .automation: service = "AppleEvents"
        case .microphone: service = "Microphone"
        }
        Task {
            await Task.detached(priority: .userInitiated) {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
                process.arguments = ["reset", service, bundleId]
                try? process.run()
                process.waitUntilExit()
            }.value
            try? await Task.sleep(for: .milliseconds(250))
            self.request(permission)
        }
    }

    /// 重启 BotDock（屏幕录制授权需重启生效）
    func relaunch() {
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config) { _, _ in
            Task { @MainActor in NSApp.terminate(nil) }
        }
    }

    // MARK: - 自动化（AppleEvents）

    /// 查询对目标 App 的 AppleEvents 授权：noErr 已授权；未运行的 App 返回 procNotFound
    nonisolated static func automationStatus(bundleId: String, ask: Bool) -> OSStatus {
        let target = NSAppleEventDescriptor(bundleIdentifier: bundleId)
        guard let desc = target.aeDesc else { return OSStatus(procNotFound) }
        return AEDeterminePermissionToAutomateTarget(desc, typeWildCard, typeWildCard, ask)
    }

    /// 静默判断是否可以对该 App 执行 AppleScript（不会触发系统授权弹窗）
    nonisolated static func canAutomate(bundleId: String) -> Bool {
        automationStatus(bundleId: bundleId, ask: false) == noErr
    }
}

extension SystemPermission {
    var title: String {
        switch self {
        case .accessibility: return "辅助功能"
        case .screenRecording: return "屏幕录制"
        case .automation: return "自动化"
        case .microphone: return "麦克风"
        }
    }

    var purpose: String {
        switch self {
        case .accessibility: return "读取当前 App 的选中文本与窗口结构"
        case .screenRecording: return "截取当前窗口或框选区域"
        case .automation: return "读取浏览器当前网址与 Finder 选中文件"
        case .microphone: return "语音输入指令"
        }
    }

    var systemImage: String {
        switch self {
        case .accessibility: return "accessibility"
        case .screenRecording: return "rectangle.dashed.badge.record"
        case .automation: return "gearshape.2"
        case .microphone: return "mic"
        }
    }

    /// 是否为核心体验必需（其余为可选增强）
    var isEssential: Bool { self == .accessibility }
}
