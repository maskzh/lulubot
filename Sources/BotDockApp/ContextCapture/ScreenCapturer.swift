import AppKit
import Foundation
import ScreenCaptureKit

/// 基于 ScreenCaptureKit 截取目标应用主窗口并落盘为临时 PNG
enum ScreenCapturer {
    /// 截图最大输出宽度（像素，兼顾可读性与模型 Token 开销）
    private static let maxCaptureWidth: Int = 1920
    /// 截图最大输出高度（像素）
    private static let maxCaptureHeight: Int = 1200

    /// 静默检查是否已授予系统屏幕录制权限（不触发系统弹窗）
    static func hasScreenRecordingPermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    /// 请求系统屏幕录制权限
    static func requestScreenRecordingPermission() {
        _ = CGRequestScreenCaptureAccess()
    }

    static func captureWindowPNG(for pid: pid_t) async -> String? {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let targetWindow = content.windows.first(where: {
                $0.owningApplication?.processID == pid && $0.isOnScreen && $0.frame.width > 50 && $0.frame.height > 50
            }) else {
                return nil
            }

            let filter = SCContentFilter(desktopIndependentWindow: targetWindow)
            let config = SCStreamConfiguration()
            let scale = min(
                1.0,
                Double(maxCaptureWidth) / max(Double(targetWindow.frame.width), 1),
                Double(maxCaptureHeight) / max(Double(targetWindow.frame.height), 1)
            )
            config.width = max(Int(Double(targetWindow.frame.width) * scale), 1)
            config.height = max(Int(Double(targetWindow.frame.height) * scale), 1)
            config.showsCursor = false

            let cgImage = try await SCScreenshotManager.captureImage(
                contentFilter: filter,
                configuration: config
            )
            let rep = NSBitmapImageRep(cgImage: cgImage)
            guard let pngData = rep.representation(using: .png, properties: [:]) else {
                return nil
            }
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("botdock-capture-\(UUID().uuidString.prefix(8)).png")
            try pngData.write(to: tempURL, options: .atomic)
            return tempURL.path
        } catch {
            return nil
        }
    }

    /// 启动系统原生交互式框选截图（支持框选区域或按空格切换单窗，取消返回 nil）
    static func captureInteractiveRegionPNG() async -> String? {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("botdock-region-\(UUID().uuidString.prefix(8)).png")

        return await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            // -i 交互式框选，-x 静音
            process.arguments = ["-i", "-x", tempURL.path]
            do {
                try process.run()
                process.waitUntilExit()
                guard process.terminationStatus == 0,
                      FileManager.default.fileExists(atPath: tempURL.path) else {
                    return nil
                }
                return tempURL.path
            } catch {
                return nil
            }
        }.value
    }
}
