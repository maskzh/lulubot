import AppKit
import ApplicationServices
import AgentBotCore
import EventKit
import Observation

/// 单项系统权限状态
enum PermissionState: Equatable {
    case granted
    case notGranted
    case needsRelaunch
}

/// 系统权限中心：负责「辅助功能」「屏幕录制」「提醒事项」「日历」的检测、按需弹窗授权、跳转系统设置、重置与重启
@MainActor
@Observable
final class PermissionCenter {
    private static let pollInterval: TimeInterval = 1
    private static let postRequestMonitorDuration: TimeInterval = 120
    private static let accessibilityRecheckDelay: TimeInterval = 0.35

    private let eventStore = EKEventStore()

    private(set) var states: [SystemPermission: PermissionState] = [:]
    private(set) var requested: Set<SystemPermission> = []
    private var timer: Timer?
    private var monitorCount = 0

    init() {
        refresh()
        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.accessibility.api"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.scheduleDelayedRefresh()
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.scheduleDelayedRefresh()
        }
    }

    private nonisolated func scheduleDelayedRefresh() {
        Task { @MainActor [weak self] in
            self?.refresh()
            try? await Task.sleep(for: .seconds(Self.accessibilityRecheckDelay))
            self?.refresh()
        }
    }

    func state(_ permission: SystemPermission) -> PermissionState {
        states[permission] ?? .notGranted
    }

    func isGranted(_ permission: SystemPermission) -> Bool {
        state(permission) == .granted
    }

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
        let next: [SystemPermission: PermissionState] = [
            .accessibility: AXIsProcessTrusted() ? .granted : .notGranted,
            .screenRecording: screenRecordingState(),
            .reminders: EKEventStore.authorizationStatus(for: .reminder) == .fullAccess ? .granted : .notGranted,
            .calendars: EKEventStore.authorizationStatus(for: .event) == .fullAccess ? .granted : .notGranted
        ]
        if next != states { states = next }
    }

    private func screenRecordingState() -> PermissionState {
        if CGPreflightScreenCaptureAccess() { return .granted }
        return requested.contains(.screenRecording) && Self.isScreenRecordingListedAsAllowed()
            ? .needsRelaunch
            : .notGranted
    }

    private static func isScreenRecordingListedAsAllowed() -> Bool {
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        let myPid = ProcessInfo.processInfo.processIdentifier
        return windows.contains { info in
            (info[kCGWindowOwnerPID as String] as? pid_t) != myPid && info[kCGWindowName as String] as? String != nil
        }
    }

    func request(_ permission: SystemPermission) {
        requested.insert(permission)
        switch permission {
        case .accessibility:
            let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
            openSystemSettings(anchor: permission.settingsAnchor)

        case .screenRecording:
            _ = CGRequestScreenCaptureAccess()
            openSystemSettings(anchor: permission.settingsAnchor)

        case .reminders:
            let status = EKEventStore.authorizationStatus(for: .reminder)
            if status == .notDetermined {
                Task { @MainActor in
                    _ = try? await eventStore.requestFullAccessToReminders()
                    refresh()
                }
            } else {
                openSystemSettings(anchor: permission.settingsAnchor)
            }

        case .calendars:
            let status = EKEventStore.authorizationStatus(for: .event)
            if status == .notDetermined {
                Task { @MainActor in
                    _ = try? await eventStore.requestFullAccessToEvents()
                    refresh()
                }
            } else {
                openSystemSettings(anchor: permission.settingsAnchor)
            }
        }
        beginMonitoring()
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.postRequestMonitorDuration) { [weak self] in
            self?.endMonitoring()
        }
    }

    private func openSystemSettings(anchor: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }

    func resetAndRequest(_ permission: SystemPermission) {
        guard let bundleId = Bundle.main.bundleIdentifier else { return }
        Task {
            _ = try? await ProcessRunner.runAsync(
                executable: "/usr/bin/tccutil",
                arguments: ["reset", permission.tccServiceName, bundleId]
            )
            try? await Task.sleep(for: .milliseconds(250))
            self.request(permission)
        }
    }

    func relaunch() {
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config) { _, _ in
            Task { @MainActor in NSApp.terminate(nil) }
        }
    }
}
