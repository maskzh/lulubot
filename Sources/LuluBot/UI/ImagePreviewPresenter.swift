import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import Observation
import SwiftUI

/// macOS 进程内原生图片预览面板控制器：
/// - 静态光栅图片完全在进程内通过 ImageIO 后台异步解码 + 缓存渲染，绕过系统 QuickLook XPC 进程外服务冷启动（从 ~1s 降至单帧秒开）
/// - 面板采用 `.nonactivatingPanel` 且 `canBecomeKey = false`，打开与关闭全程不抢夺主窗口/独立窗口 Key 状态，
///   彻底消除 Liquid Glass、侧栏、红绿灯与输入框焦点切换带来的整窗闪烁
@MainActor
final class ImagePreviewPresenter {
    static let shared = ImagePreviewPresenter()

    /// 无法读取屏幕信息时的兜底可见区域
    private static let fallbackVisibleScreen = CGRect(x: 0, y: 0, width: 1440, height: 900)
    /// 无法读取屏幕倍率时的兜底 Retina 缩放倍率
    private static let fallbackScaleFactor: CGFloat = 2.0
    /// 缩放倍率比对容差
    private static let zoomEpsilon: CGFloat = 0.01
    /// 面板淡入动画时长（秒）
    private static let fadeInDuration: TimeInterval = 0.14
    /// 面板淡出动画时长（秒）
    private static let fadeOutDuration: TimeInterval = 0.11
    /// 虚拟键码：Escape
    private static let keyCodeEscape: UInt16 = 53
    /// 虚拟键码：Space
    private static let keyCodeSpace: UInt16 = 49
    /// 虚拟键码：W（⌘W 关闭预览）
    private static let keyCodeW: UInt16 = 13
    /// 虚拟键码：= / +（⌘+ 放大）
    private static let keyCodeEqual: UInt16 = 24
    /// 虚拟键码：-（⌘- 缩小）
    private static let keyCodeMinus: UInt16 = 27
    /// 虚拟键码：0（⌘0 还原比例）
    private static let keyCodeZero: UInt16 = 29

    private let viewModel = ImagePreviewViewModel()
    private var panel: PreviewPanel?
    private var loadTask: Task<Void, Never>?
    private var localKeyMonitor: Any?
    private var resignActiveObserver: NSObjectProtocol?
    /// 显隐代际号：防止淡出回调覆盖随后立即触发的新一次打开
    private var visibilityGeneration: UInt64 = 0
    /// 当前是否处于逻辑可见态
    private(set) var isVisible = false

    private init() {}

    /// 预览静态图片：优先零延迟命中内存缓存，未命中或远程文件立即弹出轻量面板并后台解码/下载
    func preview(url: URL, isLocal: Bool = false, sourceScreenRect: CGRect? = nil) {
        loadTask?.cancel()
        loadTask = nil

        let screen = Self.targetScreen(for: sourceScreenRect)
        let scaleFactor = screen?.backingScaleFactor ?? Self.fallbackScaleFactor
        let visibleFrame = screen?.visibleFrame ?? Self.fallbackVisibleScreen
        let maxPixelSize = Self.targetMaxPixelSize(for: visibleFrame, scaleFactor: scaleFactor)

        let isRemoteFetchNeeded = url.isFileURL && RemoteFiles.shared.isRemote && !isLocal
        let resolvedLocalURL: URL? = {
            guard url.isFileURL else { return nil }
            if !isRemoteFetchNeeded {
                return FileManager.default.fileExists(atPath: url.path) ? url : nil
            }
            if let cachedPath = RemoteFiles.shared.cached(url.path) {
                return URL(fileURLWithPath: cachedPath)
            }
            return nil
        }()

        // 优先同步取已解码缓存或对话流缩略图作为 0ms 首帧
        var initialImage: NSImage?
        var hasFullResolution = false
        var knownPixelSize = MediaMetadataCache.shared.cachedImageSize(for: url)

        if let resolvedLocalURL,
           let cached = PreviewImageCache.shared.bestCachedImage(for: resolvedLocalURL, preferredMaxPixelSize: maxPixelSize) {
            initialImage = NSImage(
                cgImage: cached.image,
                size: NSSize(width: cached.image.width, height: cached.image.height)
            )
            hasFullResolution = cached.isFullTarget
            if knownPixelSize == nil {
                knownPixelSize = CGSize(width: cached.image.width, height: cached.image.height)
            }
        } else if let thumb = MediaAssetCache.shared.cachedImage(for: url) {
            initialImage = thumb
        }

        viewModel.configure(
            sourceURL: url,
            localURL: resolvedLocalURL,
            image: initialImage,
            pixelSize: knownPixelSize,
            isLoading: !hasFullResolution
        )

        let panel = ensurePanel()
        let hadPanelVisible = isVisible && panel.isVisible
        let targetFrame = ImagePreviewGeometry.macPanelFrame(
            imageSize: knownPixelSize,
            visibleScreen: visibleFrame,
            scaleFactor: scaleFactor
        )

        visibilityGeneration &+= 1
        isVisible = true
        installMonitors()

        if !hadPanelVisible {
            panel.setFrame(targetFrame, display: false)
            panel.alphaValue = 0
            panel.orderFront(nil)
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = Self.fadeInDuration
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1
            }
        } else {
            panel.setFrame(targetFrame, display: true, animate: false)
            panel.alphaValue = 1
            panel.orderFront(nil)
        }

        if hasFullResolution {
            return
        }

        let currentGeneration = visibilityGeneration
        let hadKnownSize = knownPixelSize != nil
        loadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let localFile: URL?
            if let resolvedLocalURL {
                localFile = resolvedLocalURL
            } else if isRemoteFetchNeeded {
                localFile = await RemoteFiles.shared.fetch(url)
            } else {
                localFile = nil
            }
            guard !Task.isCancelled, self.visibilityGeneration == currentGeneration else { return }

            guard let localFile, FileManager.default.fileExists(atPath: localFile.path) else {
                self.viewModel.markFailed(L("图片不存在或无法读取", "Image could not be loaded"))
                return
            }

            guard let cgImage = await PreviewImageCache.shared.loadImage(for: localFile, maxPixelSize: maxPixelSize) else {
                guard !Task.isCancelled, self.visibilityGeneration == currentGeneration else { return }
                self.viewModel.markFailed(L("无法解码此图片", "Unable to decode this image"))
                return
            }
            guard !Task.isCancelled, self.visibilityGeneration == currentGeneration else { return }

            let decodedSize = CGSize(width: cgImage.width, height: cgImage.height)
            let nsImage = NSImage(cgImage: cgImage, size: NSSize(width: decodedSize.width, height: decodedSize.height))
            if MediaMetadataCache.shared.cachedImageSize(for: url) == nil {
                MediaMetadataCache.shared.storeImageSize(decodedSize, forPath: url.path)
            }
            self.viewModel.applyLoadedImage(nsImage, localURL: localFile, pixelSize: decodedSize)

            // 仅在打开时未知尺寸的情况下补一次居中贴合，已知尺寸时零抖动
            if !hadKnownSize, let currentPanel = self.panel, self.isVisible {
                let fitted = ImagePreviewGeometry.macPanelFrame(
                    imageSize: decodedSize,
                    visibleScreen: visibleFrame,
                    scaleFactor: scaleFactor
                )
                currentPanel.setFrame(fitted, display: true, animate: false)
            }
        }
    }

    /// 丝滑关闭预览面板（全程不抢夺、不改变主窗口 Key 状态）
    func dismiss(animated: Bool = true) {
        loadTask?.cancel()
        loadTask = nil
        removeMonitors()
        guard isVisible else { return }
        isVisible = false
        visibilityGeneration &+= 1
        let dismissGeneration = visibilityGeneration

        guard let panel else { return }
        if !animated {
            panel.orderOut(nil)
            panel.alphaValue = 1
            return
        }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = Self.fadeOutDuration
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self, weak panel] in
            MainActor.assumeIsolated {
                guard let self, self.visibilityGeneration == dismissGeneration else { return }
                panel?.orderOut(nil)
                panel?.alphaValue = 1
            }
        })
    }

    // MARK: - 面板生命周期与事件监听

    private func ensurePanel() -> PreviewPanel {
        if let panel { return panel }
        let rootView = ImagePreviewContentView(
            model: viewModel,
            onOpenInDefaultApp: { [weak self] in
                guard let self else { return }
                let target = self.viewModel.localURL ?? self.viewModel.sourceURL
                guard let target else { return }
                self.dismiss(animated: false)
                RemoteFiles.shared.open(target)
            },
            onRevealInFinder: { [weak self] in
                guard let self else { return }
                let target = self.viewModel.localURL ?? self.viewModel.sourceURL
                guard let target else { return }
                self.dismiss(animated: false)
                RemoteFiles.shared.reveal(target)
            },
            onClose: { [weak self] in
                self?.dismiss(animated: true)
            }
        )
        let hosting = FirstMouseHostingView(rootView: rootView)
        let created = PreviewPanel(contentView: hosting)
        self.panel = created
        return created
    }

    private func installMonitors() {
        removeMonitors()
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let keyCode = event.keyCode
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let consumed = MainActor.assumeIsolated { () -> Bool in
                guard let self, self.isVisible else { return false }
                if keyCode == Self.keyCodeEscape || (keyCode == Self.keyCodeSpace && flags.isEmpty) {
                    self.dismiss(animated: true)
                    return true
                }
                if flags == .command {
                    switch keyCode {
                    case Self.keyCodeW:
                        self.dismiss(animated: true)
                        return true
                    case Self.keyCodeEqual:
                        self.viewModel.zoomIn()
                        return true
                    case Self.keyCodeMinus:
                        self.viewModel.zoomOut()
                        return true
                    case Self.keyCodeZero:
                        self.viewModel.resetZoom()
                        return true
                    default:
                        break
                    }
                }
                return false
            }
            return consumed ? nil : event
        }
        resignActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.dismiss(animated: false)
            }
        }
    }

    private func removeMonitors() {
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
            self.localKeyMonitor = nil
        }
        if let resignActiveObserver {
            NotificationCenter.default.removeObserver(resignActiveObserver)
            self.resignActiveObserver = nil
        }
    }

    private static func targetScreen(for sourceScreenRect: CGRect?) -> NSScreen? {
        if let rect = sourceScreenRect,
           let matched = NSScreen.screens.first(where: { $0.frame.contains(CGPoint(x: rect.midX, y: rect.midY)) }) {
            return matched
        }
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) })
            ?? NSApp.keyWindow?.screen
            ?? NSScreen.main
    }

    private static func targetMaxPixelSize(for visibleFrame: CGRect, scaleFactor: CGFloat) -> Int {
        let longestPt = max(visibleFrame.width, visibleFrame.height) * ImagePreviewGeometry.maxScreenCoverageRatio
        let computed = Int((longestPt * max(1, scaleFactor)).rounded(.up))
        return min(PreviewImageCache.defaultPreviewMaxPixelSize, max(PreviewImageCache.defaultThumbnailMaxPixelSize, computed))
    }

    /// 非激活无边框悬浮面板：绝不夺走主窗口/独立窗口 Key 状态，彻底杜绝关闭时整窗材质闪烁
    private final class PreviewPanel: NSPanel {
        init(contentView: NSView) {
            super.init(
                contentRect: NSRect(
                    x: 0,
                    y: 0,
                    width: ImagePreviewGeometry.defaultPanelWidth,
                    height: ImagePreviewGeometry.defaultPanelHeight
                ),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            isFloatingPanel = true
            level = .floating
            collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
            isOpaque = false
            backgroundColor = .clear
            hasShadow = true
            isMovableByWindowBackground = true
            hidesOnDeactivate = false
            isReleasedWhenClosed = false
            self.contentView = contentView
        }

        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    /// 覆写 acceptsFirstMouse 确保在非 Key 面板中所有按钮、双击缩放与拖拽一次响应
    private final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }
}

// MARK: - 预览视图模型与内容视图

@MainActor
@Observable
private final class ImagePreviewViewModel {
    var sourceURL: URL?
    var localURL: URL?
    var title: String = ""
    var image: NSImage?
    var pixelSize: CGSize?
    var isLoading = false
    var errorMessage: String?
    var zoomScale: CGFloat = ImagePreviewGeometry.minZoomScale
    var panOffset: CGSize = .zero

    func configure(
        sourceURL: URL,
        localURL: URL?,
        image: NSImage?,
        pixelSize: CGSize?,
        isLoading: Bool
    ) {
        self.sourceURL = sourceURL
        self.localURL = localURL
        self.title = sourceURL.lastPathComponent.isEmpty ? sourceURL.path : sourceURL.lastPathComponent
        self.image = image
        self.pixelSize = pixelSize
        self.isLoading = isLoading
        self.errorMessage = nil
        self.zoomScale = ImagePreviewGeometry.minZoomScale
        self.panOffset = .zero
    }

    func applyLoadedImage(_ image: NSImage, localURL: URL, pixelSize: CGSize) {
        self.image = image
        self.localURL = localURL
        self.pixelSize = pixelSize
        self.isLoading = false
        self.errorMessage = nil
    }

    func markFailed(_ message: String) {
        self.isLoading = false
        self.errorMessage = message
    }

    func toggleDoubleTapZoom() {
        if zoomScale > ImagePreviewGeometry.minZoomScale + 0.01 {
            resetZoom()
        } else {
            zoomScale = ImagePreviewGeometry.doubleTapZoomScale
            panOffset = .zero
        }
    }

    func zoomIn() {
        zoomScale = ImagePreviewGeometry.clampedZoom(zoomScale * ImagePreviewGeometry.zoomStepFactor)
    }

    func zoomOut() {
        let next = ImagePreviewGeometry.clampedZoom(zoomScale / ImagePreviewGeometry.zoomStepFactor)
        zoomScale = next
        if next <= ImagePreviewGeometry.minZoomScale + 0.01 {
            panOffset = .zero
        }
    }

    func resetZoom() {
        zoomScale = ImagePreviewGeometry.minZoomScale
        panOffset = .zero
    }
}

private struct ImagePreviewContentView: View {
    @Bindable var model: ImagePreviewViewModel
    let onOpenInDefaultApp: () -> Void
    let onRevealInFinder: () -> Void
    let onClose: () -> Void

    /// 工具栏图标按钮直径（pt）
    private static let toolbarIconSize: CGFloat = 26
    /// 工具栏水平内边距（pt）
    private static let headerHorizontalPadding: CGFloat = DS.Spacing.xl

    @State private var gestureBaseScale: CGFloat = ImagePreviewGeometry.minZoomScale
    @State private var gestureBaseOffset: CGSize = .zero
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider().opacity(0.45)
            canvas
        }
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: DS.Radius.panel, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: DS.Radius.panel, style: .continuous))
        .hairlineBorder(cornerRadius: DS.Radius.panel, color: DS.Stroke.controlBorder)
        .onChange(of: model.zoomScale) { _, next in
            if next <= ImagePreviewGeometry.minZoomScale + 0.01 {
                gestureBaseScale = ImagePreviewGeometry.minZoomScale
                gestureBaseOffset = .zero
            }
        }
    }

    private var headerBar: some View {
        HStack(spacing: DS.Spacing.md) {
            VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                Text(model.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let size = model.pixelSize, size.width > 0, size.height > 0 {
                    Text("\(Int(size.width)) × \(Int(size.height))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            Spacer(minLength: DS.Spacing.md)

            if model.zoomScale > ImagePreviewGeometry.minZoomScale + 0.01 {
                Button {
                    withAnimation(DS.Motion.resolve(DS.Motion.quick, reduceMotion: reduceMotion)) {
                        model.resetZoom()
                    }
                } label: {
                    Text("\(Int((model.zoomScale * 100).rounded()))%")
                        .font(.caption.monospacedDigit().weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, DS.Spacing.sm)
                        .frame(height: Self.toolbarIconSize)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .hoverTextButton()
                .help(L("还原适应尺寸 (⌘0)", "Reset Zoom (⌘0)"))
            }

            Button(action: onOpenInDefaultApp) {
                Image(systemName: "arrow.up.forward.square")
                    .font(.subheadline)
                    .frame(width: Self.toolbarIconSize, height: Self.toolbarIconSize)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .hoverIconButton()
            .help(L("在默认应用中打开", "Open in Default App"))

            if model.sourceURL?.isFileURL == true {
                Button(action: onRevealInFinder) {
                    Image(systemName: "folder")
                        .font(.subheadline)
                        .frame(width: Self.toolbarIconSize, height: Self.toolbarIconSize)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .hoverIconButton()
                .help(L("在访达中显示", "Reveal in Finder"))
            }

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.subheadline.weight(.semibold))
                    .frame(width: Self.toolbarIconSize, height: Self.toolbarIconSize)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .hoverIconButton()
            .help(L("关闭 (Esc / 空格)", "Close (Esc / Space)"))
        }
        .padding(.horizontal, Self.headerHorizontalPadding)
        .frame(height: ImagePreviewGeometry.macHeaderHeight)
    }

    private var canvas: some View {
        ZStack {
            if let image = model.image {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .scaleEffect(model.zoomScale)
                    .offset(model.panOffset)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) {
                        withAnimation(DS.Motion.resolve(DS.Motion.quick, reduceMotion: reduceMotion)) {
                            model.toggleDoubleTapZoom()
                        }
                    }
                    .gesture(magnifyGesture)
                    .gesture(dragGesture)
            } else if let errorMessage = model.errorMessage {
                VStack(spacing: DS.Spacing.md) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text(errorMessage)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            } else {
                ProgressView()
                    .controlSize(.regular)
            }
        }
        .padding(ImagePreviewGeometry.macContentPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }

    private var magnifyGesture: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                let next = ImagePreviewGeometry.clampedZoom(gestureBaseScale * value.magnification)
                model.zoomScale = next
                if next <= ImagePreviewGeometry.minZoomScale + 0.01 {
                    model.panOffset = .zero
                }
            }
            .onEnded { _ in
                gestureBaseScale = model.zoomScale
                if model.zoomScale <= ImagePreviewGeometry.minZoomScale + 0.01 {
                    model.resetZoom()
                    gestureBaseScale = ImagePreviewGeometry.minZoomScale
                    gestureBaseOffset = .zero
                }
            }
    }

    private var dragGesture: some Gesture {
        DragGesture()
            .onChanged { value in
                guard model.zoomScale > ImagePreviewGeometry.minZoomScale + 0.01 else { return }
                model.panOffset = CGSize(
                    width: gestureBaseOffset.width + value.translation.width,
                    height: gestureBaseOffset.height + value.translation.height
                )
            }
            .onEnded { _ in
                gestureBaseOffset = model.panOffset
            }
    }
}
