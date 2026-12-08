import LuluBotCore
import SwiftUI
import WebKit
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

/// 从 Artifact 网页探测出的背景主题色（用于让原生标题栏与暗色/浅色网页无缝融为一体）
public struct ArtifactPageTheme: Equatable, Sendable {
    public let red: Double
    public let green: Double
    public let blue: Double
    public let isDark: Bool

    public init(red: Double, green: Double, blue: Double, isDark: Bool) {
        self.red = red
        self.green = green
        self.blue = blue
        self.isDark = isDark
    }

    /// 相对亮度低于该阈值判定为暗色网页
    private static let darkLuminanceThreshold = 0.45
    /// 低于等于该不透明度视为透明背景
    private static let transparentAlphaThreshold = 0.05

    #if os(macOS)
    /// 转换为对应 sRGB AppKit 颜色（供窗口与 WebView 底层底色使用）
    public var nsColor: NSColor {
        NSColor(srgbRed: red, green: green, blue: blue, alpha: 1)
    }
    #endif

    /// 转换为对应 sRGB SwiftUI 颜色（供顶部渐隐虚化罩与页面主底色融合）
    public var color: Color {
        Color(.sRGB, red: red, green: green, blue: blue, opacity: 1)
    }

    /// 解析 `rgb(r, g, b)`、`rgba(r, g, b, a)` 与 CSS Color 4 `color(srgb r g b [/ a])`；完全透明时返回 nil
    public static func parseCSSColor(_ raw: String) -> ArtifactPageTheme? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let open = trimmed.firstIndex(of: "("),
              let close = trimmed.lastIndex(of: ")"),
              open < close else {
            return nil
        }
        let inner = trimmed[trimmed.index(after: open)..<close]
        let r: Double
        let g: Double
        let b: Double

        if trimmed.hasPrefix("rgb(") || trimmed.hasPrefix("rgba(") {
            let numbers = inner
                .split { $0 == "," || $0 == "/" || $0.isWhitespace }
                .compactMap { Double($0) }
            guard numbers.count >= 3 else { return nil }
            if numbers.count >= 4, numbers[3] <= transparentAlphaThreshold { return nil }
            r = min(max(numbers[0] / 255.0, 0), 1)
            g = min(max(numbers[1] / 255.0, 0), 1)
            b = min(max(numbers[2] / 255.0, 0), 1)
        } else if trimmed.hasPrefix("color(") {
            let tokens = inner.split { $0 == "/" || $0.isWhitespace }
            guard tokens.first == "srgb" else { return nil }
            let numbers = tokens.dropFirst().compactMap { Double($0) }
            guard numbers.count >= 3 else { return nil }
            if numbers.count >= 4, numbers[3] <= transparentAlphaThreshold { return nil }
            r = min(max(numbers[0], 0), 1)
            g = min(max(numbers[1], 0), 1)
            b = min(max(numbers[2], 0), 1)
        } else {
            return nil
        }

        let luminance = 0.2126 * r + 0.7152 * g + 0.0722 * b
        return ArtifactPageTheme(red: r, green: g, blue: b, isDark: luminance < darkLuminanceThreshold)
    }
}

#if os(macOS)
/// macOS Artifact 窗口外观方案：
/// 将窗口 Chrome（标题栏/工具栏）外观与内容区（SwiftUI / `WKWebView`）外观解耦，
/// 避免为匹配固定色网页覆写 `window.appearance` 时把 `WKWebView` 锁死在旧主题而无法响应系统/App 明暗切换。
public struct ArtifactWindowAppearancePlan: Equatable, Sendable {
    /// 窗口 Chrome 需要覆写的外观名；`nil` 表示直接继承系统 / `NSApp` 外观
    public let windowAppearanceName: NSAppearance.Name?
    /// 内容区（含 `WKWebView`）是否需显式回绑到系统 / `NSApp` 外观，防止继承被覆写的 `window.appearance`
    public let pinsContentToAppAppearance: Bool
    /// 窗口与 `WKWebView` 底层使用的页面主题色；`nil` 表示回退系统动态 `.windowBackgroundColor`
    public let pageTheme: ArtifactPageTheme?

    public init(
        windowAppearanceName: NSAppearance.Name?,
        pinsContentToAppAppearance: Bool,
        pageTheme: ArtifactPageTheme?
    ) {
        self.windowAppearanceName = windowAppearanceName
        self.pinsContentToAppAppearance = pinsContentToAppAppearance
        self.pageTheme = pageTheme
    }

    /// 判断给定 `NSAppearance` 是否为深色外观（兼容高对比度等变体）
    public static func isDark(_ appearance: NSAppearance) -> Bool {
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    /// 结合当前系统 / App 外观与页面实测背景色生成窗口外观方案
    public static func resolve(appIsDark: Bool, pageTheme: ArtifactPageTheme?) -> ArtifactWindowAppearancePlan {
        guard let pageTheme else {
            return ArtifactWindowAppearancePlan(
                windowAppearanceName: nil,
                pinsContentToAppAppearance: false,
                pageTheme: nil
            )
        }
        // 页面明暗与系统/App 一致时不覆写任何 appearance，保持原生继承链零延迟响应切换
        if pageTheme.isDark == appIsDark {
            return ArtifactWindowAppearancePlan(
                windowAppearanceName: nil,
                pinsContentToAppAppearance: false,
                pageTheme: pageTheme
            )
        }
        // 仅当页面背景明暗与系统/App 相反时覆写窗口标题栏外观，同时把 contentView 回绑到系统/App 外观
        return ArtifactWindowAppearancePlan(
            windowAppearanceName: pageTheme.isDark ? .darkAqua : .aqua,
            pinsContentToAppAppearance: true,
            pageTheme: pageTheme
        )
    }

    /// 将外观方案应用到指定 `NSWindow` 及其 `contentView`
    @MainActor
    @discardableResult
    public static func apply(
        to window: NSWindow,
        appAppearance: NSAppearance,
        pageTheme: ArtifactPageTheme?
    ) -> ArtifactWindowAppearancePlan {
        let plan = resolve(appIsDark: isDark(appAppearance), pageTheme: pageTheme)
        window.backgroundColor = plan.pageTheme?.nsColor ?? .windowBackgroundColor
        // 严格控制赋值顺序：先钉住 contentView 再覆写 window，或先释放 window 再释放 contentView，避免子视图外观抖动
        if plan.pinsContentToAppAppearance {
            window.contentView?.appearance = appAppearance
            window.appearance = plan.windowAppearanceName.flatMap { NSAppearance(named: $0) }
        } else {
            window.appearance = nil
            window.contentView?.appearance = nil
        }
        return plan
    }
}

/// macOS 沉浸式 Artifact 预览窗样式配置（内容铺满顶部 + 隐藏标题 + 透明无分割线紧凑工具栏）
public enum ArtifactWindowChrome {
    /// 沉浸式窗口样式掩码（包含 `.fullSizeContentView`，让网页内容铺满至窗口最顶部）
    public static let styleMask: NSWindow.StyleMask = [
        .titled,
        .closable,
        .miniaturizable,
        .resizable,
        .fullSizeContentView
    ]

    /// 将沉浸式全高内容与透明无分割线工具栏样式应用到目标 `NSWindow`
    @MainActor
    public static func configure(_ window: NSWindow) {
        window.styleMask.insert(.fullSizeContentView)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.toolbarStyle = .unifiedCompact
        window.subtitle = ""
    }
}

/// 监听有效外观变化的 `WKWebView` 子类，使系统或 App 切换明暗时能及时重测自适应网页背景色
public final class ArtifactWKWebView: WKWebView {
    public var onEffectiveAppearanceChange: (() -> Void)?

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onEffectiveAppearanceChange?()
    }
}

/// 顶部渐隐毛玻璃虚化层：在红绿灯与右侧工具栏按钮处提供柔和可读虚化，向下无痕过渡至透明且完全不拦截交互
public struct ArtifactTopFadeOverlay: View {
    /// 顶部初始态的毛玻璃基础不透明度（保持轻盈通透，不产生灰条）
    public static let restBlurOpacity: Double = 0.35
    /// 向下滚动后毛玻璃显现的目标不透明度
    public static let scrolledBlurOpacity: Double = 0.92
    /// 顶部初始态与页面主底色融合的极轻遮罩不透明度
    public static let restVeilOpacity: Double = 0.24
    /// 向下滚动后页面底色渐隐遮罩的顶部不透明度（抑制高对比文字穿透控件）
    public static let scrolledVeilOpacity: Double = 0.82
    /// 遮罩曲线采样点（采用缓出分布，消除底部边缘的生硬横线）
    private static let maskStops: [(location: CGFloat, alpha: CGFloat)] = [
        (0.00, 1.00),
        (0.36, 0.90),
        (0.62, 0.52),
        (0.84, 0.16),
        (1.00, 0.00)
    ]

    public let pageTheme: ArtifactPageTheme?
    public let scrollProgress: Double

    public init(pageTheme: ArtifactPageTheme?, scrollProgress: Double) {
        self.pageTheme = pageTheme
        self.scrollProgress = min(max(scrollProgress, 0), 1)
    }

    private var blurOpacity: Double {
        Self.restBlurOpacity + (Self.scrolledBlurOpacity - Self.restBlurOpacity) * scrollProgress
    }

    private var veilOpacity: Double {
        Self.restVeilOpacity + (Self.scrolledVeilOpacity - Self.restVeilOpacity) * scrollProgress
    }

    private var veilColor: Color {
        pageTheme?.color ?? Color(nsColor: .windowBackgroundColor)
    }

    public var body: some View {
        ZStack {
            ArtifactFadeBlurView(
                isDark: pageTheme?.isDark,
                maskStops: Self.maskStops
            )
            .opacity(blurOpacity)

            LinearGradient(
                stops: Self.maskStops.map { stop in
                    Gradient.Stop(
                        color: veilColor.opacity(veilOpacity * Double(stop.alpha)),
                        location: stop.location
                    )
                },
                startPoint: .top,
                endPoint: .bottom
            )
        }
        .frame(height: DS.Layout.artifactTopFadeHeight)
        .frame(maxWidth: .infinity)
        .ignoresSafeArea(.container, edges: .top)
        .allowsHitTesting(false)
        .animation(DS.Motion.hover, value: scrollProgress)
    }
}

/// 完全透传命中测试的 AppKit 渐隐毛玻璃视图，确保不拦截网页点击、滚轮与顶栏拖拽
private final class PassthroughVisualEffectView: NSVisualEffectView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

private struct ArtifactFadeBlurView: NSViewRepresentable {
    /// 渐隐遮罩图的纵向采样高度（像素基准），拉伸填满整个虚化层宽度
    private static let maskSampleHeight: CGFloat = 112

    let isDark: Bool?
    let maskStops: [(location: CGFloat, alpha: CGFloat)]

    func makeNSView(context: Context) -> PassthroughVisualEffectView {
        let view = PassthroughVisualEffectView()
        view.material = .headerView
        view.blendingMode = .withinWindow
        // 保持激活态渲染，避免侧边对照浏览时顶部毛玻璃退化为不透明灰条
        view.state = .active
        view.maskImage = Self.makeGradientMaskImage(stops: maskStops)
        applyAppearance(to: view)
        return view
    }

    func updateNSView(_ nsView: PassthroughVisualEffectView, context: Context) {
        applyAppearance(to: nsView)
    }

    private func applyAppearance(to view: NSVisualEffectView) {
        if let isDark {
            view.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        } else {
            view.appearance = nil
        }
    }

    /// 生成从顶部实心到底部完全透明的柔和垂直遮罩图（AppKit 坐标系原点在左下，故 top=1 对应 y=height）
    private static func makeGradientMaskImage(stops: [(location: CGFloat, alpha: CGFloat)]) -> NSImage {
        let size = NSSize(width: 1, height: maskSampleHeight)
        let image = NSImage(size: size, flipped: false) { rect in
            let colors = stops.map { NSColor(white: 0, alpha: $0.alpha) }
            let locations = stops.map(\.location)
            guard let gradient = NSGradient(colors: colors, atLocations: locations, colorSpace: .deviceGray) else {
                return false
            }
            // -90° 表示自上而下渐变（top alpha=1 -> bottom alpha=0）
            gradient.draw(in: rect, angle: -90)
            return true
        }
        image.capInsets = NSEdgeInsets()
        image.resizingMode = .stretch
        return image
    }
}
#endif

/// Mac 与 iOS 共用的沙箱 Artifact 预览视图：
/// - Mac 端由外层沉浸式透明 `NSToolbar` 承载红绿灯与右侧操作按钮，网页内容铺满至窗口最顶部并叠加轻量顶部渐隐虚化层；
/// - iOS 端采用沉浸式全屏 Sheet（铺到底部安全区 + 顶部透明悬浮 Liquid Glass 工具栏按钮）。
public struct ArtifactViewerContent: View {
    public let reference: ArtifactReference
    public let url: URL
    public let externalURL: URL?
    /// 外部刷新触发器（Mac 原生工具栏按钮驱动）
    public let externalReloadToken: Int
    public let onTitleChange: ((String?) -> Void)?
    public let onThemeChange: ((ArtifactPageTheme?) -> Void)?
    public let onClose: (() -> Void)?

    @State private var localReloadToken = 0
    @State private var pageTitle: String?
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var pageTheme: ArtifactPageTheme?
    @State private var scrollProgress: Double = 0
    @Environment(\.openURL) private var openURL

    public init(
        reference: ArtifactReference,
        url: URL,
        externalURL: URL? = nil,
        externalReloadToken: Int = 0,
        onTitleChange: ((String?) -> Void)? = nil,
        onThemeChange: ((ArtifactPageTheme?) -> Void)? = nil,
        onClose: (() -> Void)? = nil
    ) {
        self.reference = reference
        self.url = url
        self.externalURL = externalURL
        self.externalReloadToken = externalReloadToken
        self.onTitleChange = onTitleChange
        self.onThemeChange = onThemeChange
        self.onClose = onClose
    }

    private var effectiveReloadToken: Int {
        localReloadToken + externalReloadToken
    }

    private var displayTitle: String {
        if let pageTitle, !pageTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return pageTitle
        }
        return reference.id
    }

    public var body: some View {
        #if os(iOS)
        NavigationStack {
            webBody
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle(displayTitle)
                .navigationBarTitleDisplayMode(.inline)
                .toolbarBackground(.hidden, for: .navigationBar)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        if let onClose {
                            Button(action: onClose) {
                                Image(systemName: "xmark")
                                    .foregroundStyle(.primary)
                            }
                            .accessibilityLabel(L("关闭", "Close"))
                        }
                    }
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        Button {
                            errorMessage = nil
                            localReloadToken += 1
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .foregroundStyle(.primary)
                        }
                        .accessibilityLabel(L("刷新", "Reload"))
                        if let externalURL {
                            Button {
                                openURL(externalURL)
                            } label: {
                                Image(systemName: "safari")
                                    .foregroundStyle(.primary)
                            }
                            .accessibilityLabel(L("在浏览器中打开", "Open in Browser"))
                        }
                    }
                }
        }
        #else
        webBody
        #endif
    }

    private var webBody: some View {
        ZStack(alignment: .top) {
            webViewLayer

            #if os(macOS)
            if errorMessage == nil {
                ArtifactTopFadeOverlay(
                    pageTheme: pageTheme,
                    scrollProgress: scrollProgress
                )
            }
            #endif

            if let errorMessage {
                VStack(spacing: DS.Spacing.md) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text(L("无法加载该 Artifact", "Unable to load Artifact"))
                        .font(.headline)
                    Text(errorMessage)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: DS.Layout.popoverWidth)
                    Button(L("重试", "Retry")) {
                        self.errorMessage = nil
                        localReloadToken += 1
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(BrandTheme.accent)
                }
                .padding(DS.Spacing.xxl)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.background, ignoresSafeAreaEdges: .top)
            } else if isLoading {
                ProgressView()
                    .controlSize(.regular)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(false)
            }
        }
        .onChange(of: pageTitle) { _, next in
            onTitleChange?(next)
        }
    }

    @ViewBuilder
    private var webViewLayer: some View {
        let view = ArtifactWebView(
            url: url,
            reloadToken: effectiveReloadToken,
            pageTitle: $pageTitle,
            isLoading: $isLoading,
            errorMessage: $errorMessage,
            onThemeChange: { theme in
                pageTheme = theme
                onThemeChange?(theme)
            },
            onScrollProgressChange: { progress in
                scrollProgress = progress
            }
        )
        #if os(macOS)
        view.ignoresSafeArea(.container, edges: .top)
        #else
        view
        #endif
    }
}

// MARK: - 跨平台 WKWebView 封装

#if os(macOS)
public struct ArtifactWebView: NSViewRepresentable {
    public let url: URL
    public let reloadToken: Int
    @Binding public var pageTitle: String?
    @Binding public var isLoading: Bool
    @Binding public var errorMessage: String?
    public var onThemeChange: ((ArtifactPageTheme?) -> Void)?
    public var onScrollProgressChange: ((Double) -> Void)?

    public func makeCoordinator() -> ArtifactWebCoordinator {
        ArtifactWebCoordinator(
            artifactBaseURL: url,
            onTitle: { pageTitle = $0 },
            onLoading: { isLoading = $0 },
            onError: { errorMessage = $0 },
            onTheme: onThemeChange,
            onScrollProgress: onScrollProgressChange
        )
    }

    public func makeNSView(context: Context) -> ArtifactWKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        context.coordinator.configure(userContentController: config.userContentController)
        let webView = ArtifactWKWebView(frame: .zero, configuration: config)
        webView.underPageBackgroundColor = .windowBackgroundColor
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.onEffectiveAppearanceChange = { [weak coordinator = context.coordinator, weak webView] in
            guard let coordinator, let webView else { return }
            coordinator.handleEffectiveAppearanceChange(in: webView)
        }
        context.coordinator.loadIfNeeded(url: url, reloadToken: reloadToken, in: webView)
        return webView
    }

    public func updateNSView(_ webView: ArtifactWKWebView, context: Context) {
        context.coordinator.artifactBaseURL = url
        context.coordinator.onTheme = onThemeChange
        context.coordinator.onScrollProgress = onScrollProgressChange
        context.coordinator.loadIfNeeded(url: url, reloadToken: reloadToken, in: webView)
    }

    public static func dismantleNSView(_ webView: ArtifactWKWebView, coordinator: ArtifactWebCoordinator) {
        webView.onEffectiveAppearanceChange = nil
        coordinator.tearDown(userContentController: webView.configuration.userContentController)
    }
}
#elseif os(iOS)
public struct ArtifactWebView: UIViewRepresentable {
    public let url: URL
    public let reloadToken: Int
    @Binding public var pageTitle: String?
    @Binding public var isLoading: Bool
    @Binding public var errorMessage: String?
    public var onThemeChange: ((ArtifactPageTheme?) -> Void)?
    public var onScrollProgressChange: ((Double) -> Void)?

    public func makeCoordinator() -> ArtifactWebCoordinator {
        ArtifactWebCoordinator(
            artifactBaseURL: url,
            onTitle: { pageTitle = $0 },
            onLoading: { isLoading = $0 },
            onError: { errorMessage = $0 },
            onTheme: onThemeChange,
            onScrollProgress: onScrollProgressChange
        )
    }

    public func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        context.coordinator.configure(userContentController: config.userContentController)
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        context.coordinator.loadIfNeeded(url: url, reloadToken: reloadToken, in: webView)
        return webView
    }

    public func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.artifactBaseURL = url
        context.coordinator.onTheme = onThemeChange
        context.coordinator.onScrollProgress = onScrollProgressChange
        context.coordinator.loadIfNeeded(url: url, reloadToken: reloadToken, in: webView)
    }

    public static func dismantleUIView(_ webView: WKWebView, coordinator: ArtifactWebCoordinator) {
        coordinator.tearDown(userContentController: webView.configuration.userContentController)
    }
}
#endif

/// 弱引用桥接 `WKScriptMessageHandler`，避免 `WKUserContentController` 强持有协调器造成内存泄漏
private final class WeakArtifactScriptMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var coordinator: ArtifactWebCoordinator?

    init(coordinator: ArtifactWebCoordinator) {
        self.coordinator = coordinator
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        coordinator?.handleScriptMessage(message)
    }
}

@MainActor
public final class ArtifactWebCoordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
    /// 网页主题变化通知的 WebKit 消息通道名
    private static let themeChangedMessageName = "lulubotThemeChanged"
    /// 网页顶部滚动进度通知的 WebKit 消息通道名
    private static let scrollProgressMessageName = "lulubotScrollProgress"
    /// 顶部渐隐虚化层从初始态过渡至完全显现所需的滚动距离（CSS 像素）
    private static let scrollFadeDistancePx: Double = 28
    /// 兼容带 CSS 背景过渡动画页面的延迟复测时长
    private static let themeTransitionRecheckDelay: Duration = .milliseconds(320)
    /// 读取网页主背景色的轻量脚本（优先 body，透明时回退 html 根元素）
    private static let themeColorProbeScript = """
    (() => {
      const bodyBg = document.body ? getComputedStyle(document.body).backgroundColor : '';
      const htmlBg = document.documentElement ? getComputedStyle(document.documentElement).backgroundColor : '';
      const isTransparent = (c) => !c || c === 'transparent' || c === 'rgba(0, 0, 0, 0)';
      return !isTransparent(bodyBg) ? bodyBg : htmlBg;
    })()
    """
    /// 监听系统 prefers-color-scheme 变化与页面根节点主题属性变更的注入脚本
    private static let themeObserverScript = """
    (() => {
      if (window.__lulubotThemeObserverInstalled) return;
      window.__lulubotThemeObserverInstalled = true;
      const notify = () => {
        const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.\(themeChangedMessageName);
        if (handler) handler.postMessage(null);
      };
      if (window.matchMedia) {
        const mq = window.matchMedia('(prefers-color-scheme: dark)');
        if (mq.addEventListener) mq.addEventListener('change', notify);
        else if (mq.addListener) mq.addListener(notify);
      }
      if (typeof MutationObserver !== 'undefined') {
        const observer = new MutationObserver(notify);
        const options = { attributes: true, attributeFilter: ['class', 'style', 'data-theme', 'data-color-scheme'] };
        if (document.documentElement) observer.observe(document.documentElement, options);
        if (document.body) observer.observe(document.body, options);
      }
    })();
    """
    /// 监听窗口与内部滚动容器顶部滚动进度的注入脚本（阈值去重，驱动顶部渐隐虚化强度）
    private static let scrollObserverScript = """
    (() => {
      if (window.__lulubotScrollObserverInstalled) return;
      window.__lulubotScrollObserverInstalled = true;
      const distance = \(scrollFadeDistancePx);
      let lastSent = -1;
      const report = (target) => {
        let offset = window.scrollY || window.pageYOffset || 0;
        if (offset <= 0 && target && target !== document && target !== window && typeof target.scrollTop === 'number') {
          offset = target.scrollTop;
        }
        const progress = Math.min(1, Math.max(0, offset / distance));
        if (lastSent >= 0 && Math.abs(progress - lastSent) < 0.02 && progress !== 0 && progress !== 1) return;
        lastSent = progress;
        const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.\(scrollProgressMessageName);
        if (handler) handler.postMessage(progress);
      };
      document.addEventListener('scroll', (event) => {
        report(event ? event.target : null);
      }, { capture: true, passive: true });
      report(null);
    })();
    """

    var artifactBaseURL: URL
    var onTheme: ((ArtifactPageTheme?) -> Void)?
    var onScrollProgress: ((Double) -> Void)?
    private let onTitle: (String?) -> Void
    private let onLoading: (Bool) -> Void
    private let onError: (String?) -> Void
    private var lastURL: URL?
    private var lastReloadToken = -1
    private var hasFinishedNavigation = false
    private var hasReportedTheme = false
    private var lastReportedTheme: ArtifactPageTheme?
    private var themeProbeTask: Task<Void, Never>?

    public init(
        artifactBaseURL: URL,
        onTitle: @escaping (String?) -> Void,
        onLoading: @escaping (Bool) -> Void,
        onError: @escaping (String?) -> Void,
        onTheme: ((ArtifactPageTheme?) -> Void)?,
        onScrollProgress: ((Double) -> Void)? = nil
    ) {
        self.artifactBaseURL = artifactBaseURL
        self.onTitle = onTitle
        self.onLoading = onLoading
        self.onError = onError
        self.onTheme = onTheme
        self.onScrollProgress = onScrollProgress
    }

    /// 注入网页明暗与滚动变化观察脚本并注册弱引用消息处理器
    public func configure(userContentController: WKUserContentController) {
        let handler = WeakArtifactScriptMessageHandler(coordinator: self)
        userContentController.removeScriptMessageHandler(forName: Self.themeChangedMessageName)
        userContentController.removeScriptMessageHandler(forName: Self.scrollProgressMessageName)
        userContentController.add(handler, name: Self.themeChangedMessageName)
        userContentController.add(handler, name: Self.scrollProgressMessageName)
        let themeScript = WKUserScript(source: Self.themeObserverScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
        let scrollScript = WKUserScript(source: Self.scrollObserverScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
        userContentController.addUserScript(themeScript)
        userContentController.addUserScript(scrollScript)
    }

    /// 移除脚本消息处理器并取消待执行的延迟探测任务
    public func tearDown(userContentController: WKUserContentController) {
        themeProbeTask?.cancel()
        themeProbeTask = nil
        userContentController.removeScriptMessageHandler(forName: Self.themeChangedMessageName)
        userContentController.removeScriptMessageHandler(forName: Self.scrollProgressMessageName)
    }

    func loadIfNeeded(url: URL, reloadToken: Int, in webView: WKWebView) {
        guard lastURL != url || lastReloadToken != reloadToken else { return }
        let isNewURL = lastURL != url
        lastURL = url
        lastReloadToken = reloadToken
        hasFinishedNavigation = false
        hasReportedTheme = false
        themeProbeTask?.cancel()
        onScrollProgress?(0)
        if isNewURL {
            lastReportedTheme = nil
            #if os(macOS)
            webView.underPageBackgroundColor = .windowBackgroundColor
            #endif
        }
        onLoading(true)
        onError(nil)
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        webView.load(request)
    }

    /// 系统或 App 明暗外观切换时触发：等页面完成媒体查询样式重算后重测背景色
    public func handleEffectiveAppearanceChange(in webView: WKWebView) {
        guard hasFinishedNavigation else { return }
        scheduleThemeProbe(in: webView, includeTransitionRecheck: true)
    }

    fileprivate func handleScriptMessage(_ message: WKScriptMessage) {
        switch message.name {
        case Self.themeChangedMessageName:
            guard let webView = message.webView, hasFinishedNavigation else { return }
            scheduleThemeProbe(in: webView, includeTransitionRecheck: true)
        case Self.scrollProgressMessageName:
            if let value = message.body as? Double {
                onScrollProgress?(min(max(value, 0), 1))
            } else if let number = message.body as? NSNumber {
                onScrollProgress?(min(max(number.doubleValue, 0), 1))
            }
        default:
            break
        }
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        hasFinishedNavigation = true
        onLoading(false)
        onError(nil)
        onTitle(webView.title)
        probePageTheme(in: webView)
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        guard (error as NSError).code != NSURLErrorCancelled else { return }
        handleLoadFailure(in: webView, error: error)
    }

    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        guard (error as NSError).code != NSURLErrorCancelled else { return }
        handleLoadFailure(in: webView, error: error)
    }

    private func handleLoadFailure(in webView: WKWebView, error: any Error) {
        hasFinishedNavigation = false
        themeProbeTask?.cancel()
        onLoading(false)
        onError(error.localizedDescription)
        reportTheme(nil, in: webView)
    }

    private func scheduleThemeProbe(in webView: WKWebView, includeTransitionRecheck: Bool) {
        themeProbeTask?.cancel()
        themeProbeTask = Task { @MainActor [weak self, weak webView] in
            // 退让一帧，等待 WebKit 完成 @media (prefers-color-scheme) 重排着色
            await Task.yield()
            guard !Task.isCancelled, let self, let webView else { return }
            self.probePageTheme(in: webView)
            guard includeTransitionRecheck else { return }
            try? await Task.sleep(for: Self.themeTransitionRecheckDelay)
            guard !Task.isCancelled else { return }
            self.probePageTheme(in: webView)
        }
    }

    private func probePageTheme(in webView: WKWebView) {
        webView.evaluateJavaScript(Self.themeColorProbeScript) { [weak self, weak webView] result, _ in
            Task { @MainActor [weak self, weak webView] in
                guard let self, let webView else { return }
                let theme = (result as? String).flatMap(ArtifactPageTheme.parseCSSColor)
                self.reportTheme(theme, in: webView)
            }
        }
    }

    private func reportTheme(_ theme: ArtifactPageTheme?, in webView: WKWebView) {
        #if os(macOS)
        webView.underPageBackgroundColor = theme?.nsColor ?? .windowBackgroundColor
        #endif
        guard !hasReportedTheme || lastReportedTheme != theme else { return }
        hasReportedTheme = true
        lastReportedTheme = theme
        onTheme?(theme)
    }

    public func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let targetURL = navigationAction.request.url {
            openExternally(targetURL)
        }
        return nil
    }

    private func openExternally(_ url: URL) {
        #if os(macOS)
        NSWorkspace.shared.open(url)
        #elseif os(iOS)
        UIApplication.shared.open(url)
        #endif
    }
}
