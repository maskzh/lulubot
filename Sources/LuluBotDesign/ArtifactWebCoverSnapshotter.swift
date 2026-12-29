import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import WebKit
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

#if os(macOS)
private typealias SnapshotPlatformImage = NSImage
#elseif os(iOS)
private typealias SnapshotPlatformImage = UIImage
#endif

/// 网页制品封面离屏快照器（Mac 与 iOS 共用）：
/// 严格串行单队列（并发 1）按 `(serverId, artifactId, version)` 去重合并调用方，
/// 失败键本会话内不再重截，队列空闲时释放全部 WebKit 资源
@MainActor
public final class ArtifactWebCoverSnapshotter {
    public static let shared = ArtifactWebCoverSnapshotter()

    /// 离屏视口边长（固定正方形，保证两端裁剪一致）
    private static let viewportSide: CGFloat = 720
    /// 输出封面最大边像素
    nonisolated private static let outputMaxPixelSize: CGFloat = 600
    /// JPEG 压缩质量
    nonisolated private static let jpegQuality: CGFloat = 0.85
    /// 页面加载完成后等待内联脚本 / SVG / Canvas 完成首屏绘制的时长
    private static let settleDelay: Duration = .milliseconds(350)
    /// 单页快照总超时
    private static let jobTimeout: Duration = .seconds(6)
    /// iOS 不可见宿主容器透明度（保证 WebKit 合成真实画面又肉眼不可见）
    private static let hostAlpha: CGFloat = 0.01
    /// macOS 离屏辅助窗口移出屏幕的偏移量
    private static let offscreenOrigin: CGFloat = 20_000

    /// 任务去重键
    private struct JobKey: Hashable {
        let serverId: String
        let artifactId: String
        let version: Int
    }

    /// 排队中的快照任务
    private struct Job {
        let key: JobKey
        let url: URL
        let continuation: CheckedContinuation<Data?, Never>
    }

    /// 同一键的并发调用合并到同一个任务
    private var inFlight: [JobKey: Task<Data?, Never>] = [:]
    /// 串行等待队列
    private var pending: [Job] = []
    /// 当前执行中的键
    private var activeKey: JobKey?
    /// 本会话内失败的键，避免反复重截
    private var failedKeys: Set<JobKey> = []

    private init() {}

    /// 截取指定网页地址的封面 JPEG；同一 `(serverId, artifactId, version)` 并发调用合并，失败返回 nil
    public func snapshot(url: URL, serverId: String, artifactId: String, version: Int) async -> Data? {
        let key = JobKey(serverId: serverId, artifactId: artifactId, version: version)
        if failedKeys.contains(key) { return nil }
        if let existing = inFlight[key] { return await existing.value }
        let task = Task<Data?, Never> { @MainActor in
            await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
                self.enqueue(Job(key: key, url: url, continuation: continuation))
            }
        }
        inFlight[key] = task
        let data = await task.value
        inFlight[key] = nil
        return data
    }

    private func enqueue(_ job: Job) {
        pending.append(job)
        startNextIfNeeded()
    }

    private func startNextIfNeeded() {
        guard activeKey == nil, !pending.isEmpty else { return }
        let job = pending.removeFirst()
        activeKey = job.key
        Task { @MainActor in
            let data = await self.capture(url: job.url)
            if data == nil { self.failedKeys.insert(job.key) }
            job.continuation.resume(returning: data)
            if self.activeKey == job.key { self.activeKey = nil }
            self.startNextIfNeeded()
        }
    }

    private func capture(url: URL) async -> Data? {
        let deadline = ContinuousClock.now + Self.jobTimeout
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let frame = CGRect(x: 0, y: 0, width: Self.viewportSide, height: Self.viewportSide)
        let webView = WKWebView(frame: frame, configuration: config)

        #if os(macOS)
        webView.appearance = NSAppearance(named: .aqua)
        webView.underPageBackgroundColor = .white
        let hostWindow = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        hostWindow.isReleasedWhenClosed = false
        hostWindow.alphaValue = 0
        hostWindow.appearance = NSAppearance(named: .aqua)
        let container = NSView(frame: frame)
        webView.frame = container.bounds
        container.addSubview(webView)
        hostWindow.contentView = container
        hostWindow.setFrameOrigin(NSPoint(x: -Self.offscreenOrigin, y: -Self.offscreenOrigin))
        container.layoutSubtreeIfNeeded()
        defer {
            webView.navigationDelegate = nil
            webView.stopLoading()
            hostWindow.contentView = nil
            hostWindow.close()
        }
        #elseif os(iOS)
        webView.overrideUserInterfaceStyle = .light
        webView.underPageBackgroundColor = .white
        // 关闭安全区自动内边距，保证网页从 (0, 0) 完整铺满 720×720 视口，不出现顶部白条
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        let container = UIView(frame: frame)
        container.alpha = Self.hostAlpha
        container.isUserInteractionEnabled = false
        container.insetsLayoutMarginsFromSafeArea = false
        webView.frame = container.bounds
        container.addSubview(webView)
        let hostWindow = Self.findHostWindow()
        hostWindow?.insertSubview(container, at: 0)
        defer {
            webView.navigationDelegate = nil
            webView.stopLoading()
            container.removeFromSuperview()
        }
        #endif

        let waiter = CoverNavigationWaiter()
        webView.navigationDelegate = waiter
        webView.load(URLRequest(url: url))
        let timeoutTask = Task { @MainActor in
            let remaining = deadline - ContinuousClock.now
            if remaining > .zero { try? await Task.sleep(for: remaining) }
            guard !Task.isCancelled else { return }
            waiter.finish(false)
        }
        let loaded = await waiter.wait()
        timeoutTask.cancel()
        guard loaded else { return nil }
        let settleRemaining = deadline - ContinuousClock.now
        guard settleRemaining > .zero else { return nil }
        try? await Task.sleep(for: min(Self.settleDelay, settleRemaining))
        guard !Task.isCancelled else { return nil }

        let snapshotConfig = WKSnapshotConfiguration()
        snapshotConfig.rect = CGRect(origin: .zero, size: frame.size)
        snapshotConfig.snapshotWidth = NSNumber(value: Double(Self.viewportSide))
        return await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
            webView.takeSnapshot(with: snapshotConfig) { image, _ in
                guard let image else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: Self.encodeJPEG(from: image))
            }
        }
    }

    #if os(iOS)
    /// 查找当前 keyWindow（必要时退回首个窗口）作为不可见宿主
    private static func findHostWindow() -> UIWindow? {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
        return windows.first(where: \.isKeyWindow) ?? windows.first
    }
    #endif

    /// 把快照图按最大边 600px 降采样并编码为 JPEG
    nonisolated private static func encodeJPEG(from image: SnapshotPlatformImage) -> Data? {
        #if os(macOS)
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        #elseif os(iOS)
        guard let cgImage = image.cgImage else { return nil }
        #endif
        let width = CGFloat(cgImage.width)
        let height = CGFloat(cgImage.height)
        guard width > 0, height > 0 else { return nil }
        let scale = min(1, outputMaxPixelSize / max(width, height))
        let targetWidth = max(1, Int((width * scale).rounded()))
        let targetHeight = max(1, Int((height * scale).rounded()))
        guard let context = CGContext(
            data: nil,
            width: targetWidth,
            height: targetHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .high
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
        guard let scaled = context.makeImage() else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, scaled, [kCGImageDestinationLossyCompressionQuality: jpegQuality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }
}

/// 等待单页导航结束（成功 / 失败 / 超时统一通过 finish 恢复一次）
@MainActor
private final class CoverNavigationWaiter: NSObject, WKNavigationDelegate {
    private var continuation: CheckedContinuation<Bool, Never>?
    private var result: Bool?

    func wait() async -> Bool {
        if let result { return result }
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
    }

    func finish(_ loaded: Bool) {
        guard result == nil else { return }
        result = loaded
        if let continuation {
            self.continuation = nil
            continuation.resume(returning: loaded)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finish(true)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        finish(false)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        finish(false)
    }
}
