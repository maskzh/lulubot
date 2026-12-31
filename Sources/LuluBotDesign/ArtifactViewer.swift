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
    #elseif os(iOS)
    /// 转换为对应 sRGB UIKit 颜色（供 WebView 底层底色使用）
    public var uiColor: UIColor {
        UIColor(red: red, green: green, blue: blue, alpha: 1)
    }
    #endif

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

/// macOS Artifact 预览窗的纯透明无标题栏与精简工具栏配置（窗口控制器与单测共用唯一真源）
public enum ArtifactWindowChrome {
    /// 预览窗标准样式掩码（包含 `.fullSizeContentView`，让网页内容铺满窗口顶端）
    public static let styleMask: NSWindow.StyleMask = [
        .titled, .closable, .miniaturizable, .resizable, .fullSizeContentView
    ]
    /// 预览窗原生工具栏标识
    public static let toolbarIdentifier = NSToolbar.Identifier("LuluBotArtifactToolbar")
    /// 刷新按钮工具栏项标识
    public static let reloadItemIdentifier = NSToolbarItem.Identifier("artifact.reload")
    /// 工具栏默认与允许的项清单（仅保留弹性占位与刷新按钮，不包含 Safari 按钮）
    public static let toolbarItemIdentifiers: [NSToolbarItem.Identifier] = [
        .flexibleSpace,
        reloadItemIdentifier
    ]

    /// 配置纯透明无标题栏与单行精简工具栏（不添加任何顶部毛玻璃或渐隐遮罩）
    @MainActor
    public static func configure(window: NSWindow, toolbarDelegate: any NSToolbarDelegate) {
        window.styleMask.insert(.fullSizeContentView)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.toolbarStyle = .unifiedCompact

        let toolbar = NSToolbar(identifier: toolbarIdentifier)
        toolbar.delegate = toolbarDelegate
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar
    }

    /// 构造预览窗工具栏项（仅支持刷新按钮）
    @MainActor
    public static func makeToolbarItem(
        identifier: NSToolbarItem.Identifier,
        target: AnyObject?,
        reloadAction: Selector
    ) -> NSToolbarItem? {
        guard identifier == reloadItemIdentifier else { return nil }
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = L("刷新", "Reload")
        item.toolTip = L("刷新页面 (⌘R)", "Reload (⌘R)")
        item.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: item.label)
        item.target = target
        item.action = reloadAction
        return item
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
#endif

/// iOS Artifact 预览页导航栏 Chrome 外观方案：
/// 将导航栏（含 Liquid Glass 按钮）外观与内容区 `WKWebView` 外观解耦，
/// 避免为匹配固定色网页覆写导航栈 `colorScheme` 时把 `WKWebView` 锁死而无法响应系统明暗切换。
public struct ArtifactNavigationChromePlan: Equatable, Sendable {
    /// 导航栏 Chrome 需要覆写的明暗外观；`nil` 表示直接继承系统外观
    public let chromeIsDark: Bool?
    /// 内容区 `WKWebView` 是否需显式回绑到真实系统外观，防止继承被覆写的导航栈外观
    public let pinsContentToSystemAppearance: Bool

    public init(chromeIsDark: Bool?, pinsContentToSystemAppearance: Bool) {
        self.chromeIsDark = chromeIsDark
        self.pinsContentToSystemAppearance = pinsContentToSystemAppearance
    }

    /// 结合当前系统外观与网页实测背景主题生成导航栏外观方案
    public static func resolve(systemIsDark: Bool, pageTheme: ArtifactPageTheme?) -> ArtifactNavigationChromePlan {
        guard let pageTheme else {
            return ArtifactNavigationChromePlan(chromeIsDark: nil, pinsContentToSystemAppearance: false)
        }
        // 网页明暗与系统一致时不覆写外观，保持原生继承链零延迟响应切换
        if pageTheme.isDark == systemIsDark {
            return ArtifactNavigationChromePlan(chromeIsDark: nil, pinsContentToSystemAppearance: false)
        }
        // 网页背景明暗与系统相反时仅覆写导航栈外观，同时把 WKWebView 回绑到真实系统外观
        return ArtifactNavigationChromePlan(chromeIsDark: pageTheme.isDark, pinsContentToSystemAppearance: true)
    }
}


/// Mac 与 iOS 共用的沙箱 Artifact 预览视图：
/// - Mac 端不自绘顶栏，网页忽略顶部安全区铺满窗口顶端，由外层纯透明无标题栏的原生工具栏仅承载刷新按钮；
/// - iOS 端采用无标题纯透明顶栏，网页铺满上下安全区（顶部以随页面滚动的内边距避让按钮、不绘制顶栏底色），仅保留关闭与刷新按钮。
public struct ArtifactViewerContent: View {
    public let reference: ArtifactReference
    public let url: URL
    /// 外部刷新触发器（Mac 原生工具栏按钮驱动）
    public let externalReloadToken: Int
    public let onTitleChange: ((String?) -> Void)?
    public let onThemeChange: ((ArtifactPageTheme?) -> Void)?
    public let onClose: (() -> Void)?

    @Environment(\.colorScheme) private var systemColorScheme
    @State private var localReloadToken = 0
    @State private var pageTitle: String?
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var pageTheme: ArtifactPageTheme?

    public init(
        reference: ArtifactReference,
        url: URL,
        externalReloadToken: Int = 0,
        onTitleChange: ((String?) -> Void)? = nil,
        onThemeChange: ((ArtifactPageTheme?) -> Void)? = nil,
        onClose: (() -> Void)? = nil
    ) {
        self.reference = reference
        self.url = url
        self.externalReloadToken = externalReloadToken
        self.onTitleChange = onTitleChange
        self.onThemeChange = onThemeChange
        self.onClose = onClose
    }

    private var effectiveReloadToken: Int {
        localReloadToken + externalReloadToken
    }

    /// 导航栏 Chrome 外观方案：网页明暗与系统相反时覆写导航栈外观
    private var chromePlan: ArtifactNavigationChromePlan {
        ArtifactNavigationChromePlan.resolve(systemIsDark: systemColorScheme == .dark, pageTheme: pageTheme)
    }

    /// 导航栈实际生效的外观：未覆写时直接沿用系统外观
    private var chromeColorScheme: ColorScheme {
        switch chromePlan.chromeIsDark {
        case .some(true): return .dark
        case .some(false): return .light
        case .none: return systemColorScheme
        }
    }

    /// 记录页面主题并继续转发给外部回调
    private func handleThemeChange(_ theme: ArtifactPageTheme?) {
        #if os(iOS)
        pageTheme = theme
        #endif
        onThemeChange?(theme)
    }

    public var body: some View {
        #if os(iOS)
        NavigationStack {
            webBody
                .ignoresSafeArea(edges: [.top, .bottom])
                .navigationBarTitleDisplayMode(.inline)
                .toolbarBackground(.hidden, for: .navigationBar)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        if let onClose {
                            Button(role: .close, action: onClose)
                        }
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            errorMessage = nil
                            localReloadToken += 1
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .foregroundStyle(Color.primary)
                        }
                        .tint(.primary)
                        .accessibilityLabel(L("刷新", "Reload"))
                    }
                }
        }
        // 始终显式传入外观（无覆写时即系统外观），保持视图结构稳定不重建 WKWebView
        .environment(\.colorScheme, chromeColorScheme)
        .onChange(of: url) { _, _ in
            pageTheme = nil
        }
        #else
        webBody
            .ignoresSafeArea(edges: .top)
        #endif
    }

    private var webBody: some View {
        ZStack {
            artifactWebView

            if let errorMessage {
                VStack(spacing: DS.Spacing.md) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text(L("无法加载该网页", "Unable to load page"))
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
                    .brandProminentButtonStyle()
                }
                .padding(DS.Spacing.xxl)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.background)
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

    private var artifactWebView: some View {
        #if os(iOS)
        ArtifactWebView(
            url: url,
            reloadToken: effectiveReloadToken,
            pageTitle: $pageTitle,
            isLoading: $isLoading,
            errorMessage: $errorMessage,
            onThemeChange: handleThemeChange,
            systemColorScheme: systemColorScheme,
            pinsContentToSystemAppearance: chromePlan.pinsContentToSystemAppearance
        )
        #else
        ArtifactWebView(
            url: url,
            reloadToken: effectiveReloadToken,
            pageTitle: $pageTitle,
            isLoading: $isLoading,
            errorMessage: $errorMessage,
            onThemeChange: handleThemeChange
        )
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

    public func makeCoordinator() -> ArtifactWebCoordinator {
        ArtifactWebCoordinator(
            artifactBaseURL: url,
            onTitle: { pageTitle = $0 },
            onLoading: { isLoading = $0 },
            onError: { errorMessage = $0 },
            onTheme: onThemeChange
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
        context.coordinator.loadIfNeeded(url: url, reloadToken: reloadToken, in: webView)
    }

    public static func dismantleNSView(_ webView: ArtifactWKWebView, coordinator: ArtifactWebCoordinator) {
        webView.onEffectiveAppearanceChange = nil
        coordinator.tearDown(userContentController: webView.configuration.userContentController)
    }
}
#elseif os(iOS)
/// 网页铺满顶部（页面背景延伸到顶栏之下，不绘制顶栏底色），用根元素上内边距让出顶部安全区，避让关闭与刷新按钮；边距随页面滚动，不常驻占位
private final class ArtifactInsetWebView: WKWebView {
    /// 尚未挂到窗口时暂存的加载请求；确定后先注入文档起始脚本再加载，避免页面先渲染再整体下移
    private var pendingRequest: URLRequest?
    /// 是否已注入文档起始的顶部边距脚本（脚本只注入一次，后续变化靠 `applyTopMargin` 更新）
    private var hasInstalledStartScript = false

    override init(frame: CGRect, configuration: WKWebViewConfiguration) {
        super.init(frame: frame, configuration: configuration)
        scrollView.contentInsetAdjustmentBehavior = .never
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func load(_ request: URLRequest) -> WKNavigation? {
        // 尚未挂到窗口时安全区还不可信，先暂存，首次布局后再加载
        guard hasInstalledStartScript || window != nil else {
            pendingRequest = request
            return nil
        }
        installStartScriptIfNeeded()
        return super.load(request)
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        applyTopMargin()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // 首次布局时安全区已就绪（即便为 0 也照常加载），冲掉暂存的请求
        if let request = pendingRequest, window != nil {
            pendingRequest = nil
            _ = load(request)
        }
    }

    /// 文档起始就写入顶部内边距，首帧即在正确位置
    private func installStartScriptIfNeeded() {
        guard !hasInstalledStartScript else { return }
        hasInstalledStartScript = true
        let script = WKUserScript(
            source: "document.documentElement.style.setProperty('padding-top','\(safeAreaInsets.top)px','important')",
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        )
        configuration.userContentController.addUserScript(script)
    }

    /// 把顶部安全区写成根元素上内边距（页面背景属于画布，会自然铺进边距）；页面加载完成与安全区变化时都要调用
    func applyTopMargin() {
        // 未声明 viewport 的页面按桌面宽度缩放渲染，需按当前缩放折算成 CSS 像素才等于安全区点数
        let script = """
        (() => {
          const scale = (window.visualViewport && window.visualViewport.scale) || 1;
          document.documentElement.style.setProperty('padding-top', (\(safeAreaInsets.top) / scale) + 'px', 'important');
        })()
        """
        evaluateJavaScript(script)
    }
}

public struct ArtifactWebView: UIViewRepresentable {
    public let url: URL
    public let reloadToken: Int
    @Binding public var pageTitle: String?
    @Binding public var isLoading: Bool
    @Binding public var errorMessage: String?
    public var onThemeChange: ((ArtifactPageTheme?) -> Void)?
    /// 真实系统外观（供 WKWebView 回绑，避免被导航栈外观覆写锁死 prefers-color-scheme）
    public var systemColorScheme: ColorScheme
    /// 导航栈外观是否已被覆写；覆写时必须把 WKWebView 显式钉回真实系统外观
    public var pinsContentToSystemAppearance: Bool

    public func makeCoordinator() -> ArtifactWebCoordinator {
        ArtifactWebCoordinator(
            artifactBaseURL: url,
            onTitle: { pageTitle = $0 },
            onLoading: { isLoading = $0 },
            onError: { errorMessage = $0 },
            onTheme: onThemeChange
        )
    }

    public func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        context.coordinator.configure(userContentController: config.userContentController)
        let webView = ArtifactInsetWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        context.coordinator.syncSystemAppearance(
            systemColorScheme: systemColorScheme,
            pinsContentToSystemAppearance: pinsContentToSystemAppearance,
            in: webView
        )
        context.coordinator.loadIfNeeded(url: url, reloadToken: reloadToken, in: webView)
        return webView
    }

    public func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.artifactBaseURL = url
        context.coordinator.onTheme = onThemeChange
        context.coordinator.syncSystemAppearance(
            systemColorScheme: systemColorScheme,
            pinsContentToSystemAppearance: pinsContentToSystemAppearance,
            in: webView
        )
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
        coordinator?.handleThemeChangeMessage(from: message.webView)
    }
}

@MainActor
public final class ArtifactWebCoordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
    /// 网页主题变化通知的 WebKit 消息通道名
    private static let themeChangedMessageName = "lulubotThemeChanged"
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

    var artifactBaseURL: URL
    var onTheme: ((ArtifactPageTheme?) -> Void)?
    private let onTitle: (String?) -> Void
    private let onLoading: (Bool) -> Void
    private let onError: (String?) -> Void
    private var lastURL: URL?
    private var lastReloadToken = -1
    private var hasFinishedNavigation = false
    private var hasReportedTheme = false
    private var lastReportedTheme: ArtifactPageTheme?
    private var themeProbeTask: Task<Void, Never>?
    #if os(iOS)
    /// 上一次同步的真实系统外观，用于系统明暗切换时触发网页重测
    private var lastSystemIsDark: Bool?
    #endif

    public init(
        artifactBaseURL: URL,
        onTitle: @escaping (String?) -> Void,
        onLoading: @escaping (Bool) -> Void,
        onError: @escaping (String?) -> Void,
        onTheme: ((ArtifactPageTheme?) -> Void)?
    ) {
        self.artifactBaseURL = artifactBaseURL
        self.onTitle = onTitle
        self.onLoading = onLoading
        self.onError = onError
        self.onTheme = onTheme
    }

    /// 注入网页明暗变化观察脚本并注册弱引用消息处理器
    public func configure(userContentController: WKUserContentController) {
        userContentController.removeScriptMessageHandler(forName: Self.themeChangedMessageName)
        userContentController.add(WeakArtifactScriptMessageHandler(coordinator: self), name: Self.themeChangedMessageName)
        let script = WKUserScript(source: Self.themeObserverScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
        userContentController.addUserScript(script)
    }

    /// 移除脚本消息处理器并取消待执行的延迟探测任务
    public func tearDown(userContentController: WKUserContentController) {
        themeProbeTask?.cancel()
        themeProbeTask = nil
        userContentController.removeScriptMessageHandler(forName: Self.themeChangedMessageName)
    }

    func loadIfNeeded(url: URL, reloadToken: Int, in webView: WKWebView) {
        guard lastURL != url || lastReloadToken != reloadToken else { return }
        let isNewURL = lastURL != url
        lastURL = url
        lastReloadToken = reloadToken
        hasFinishedNavigation = false
        hasReportedTheme = false
        themeProbeTask?.cancel()
        if isNewURL {
            lastReportedTheme = nil
            #if os(macOS)
            webView.underPageBackgroundColor = .windowBackgroundColor
            #elseif os(iOS)
            webView.underPageBackgroundColor = .systemBackground
            #endif
        }
        onLoading(true)
        onError(nil)
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        webView.load(request)
    }

    #if os(iOS)
    /// 同步真实系统外观：导航栈外观被覆写时把 WKWebView 钉回真实系统外观，并在系统明暗切换时重测网页背景色
    func syncSystemAppearance(
        systemColorScheme: ColorScheme,
        pinsContentToSystemAppearance: Bool,
        in webView: WKWebView
    ) {
        let isDark = systemColorScheme == .dark
        let desiredStyle: UIUserInterfaceStyle = pinsContentToSystemAppearance ? (isDark ? .dark : .light) : .unspecified
        if webView.overrideUserInterfaceStyle != desiredStyle {
            webView.overrideUserInterfaceStyle = desiredStyle
        }
        let systemChanged = lastSystemIsDark != nil && lastSystemIsDark != isDark
        lastSystemIsDark = isDark
        if systemChanged {
            handleEffectiveAppearanceChange(in: webView)
        }
    }
    #endif

    /// 系统或 App 明暗外观切换时触发：等页面完成媒体查询样式重算后重测背景色
    public func handleEffectiveAppearanceChange(in webView: WKWebView) {
        guard hasFinishedNavigation else { return }
        scheduleThemeProbe(in: webView, includeTransitionRecheck: true)
    }

    fileprivate func handleThemeChangeMessage(from webView: WKWebView?) {
        guard let webView, hasFinishedNavigation else { return }
        scheduleThemeProbe(in: webView, includeTransitionRecheck: true)
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        hasFinishedNavigation = true
        onLoading(false)
        onError(nil)
        onTitle(webView.title)
        #if os(iOS)
        (webView as? ArtifactInsetWebView)?.applyTopMargin()
        #endif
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
        #elseif os(iOS)
        webView.underPageBackgroundColor = theme?.uiColor ?? .systemBackground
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
