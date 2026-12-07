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

    /// 解析 `rgb(r, g, b)` / `rgba(r, g, b, a)`；完全透明时返回 nil
    public static func parseCSSColor(_ raw: String) -> ArtifactPageTheme? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard trimmed.hasPrefix("rgb(") || trimmed.hasPrefix("rgba("),
              let open = trimmed.firstIndex(of: "("),
              let close = trimmed.lastIndex(of: ")") else {
            return nil
        }
        let inner = trimmed[trimmed.index(after: open)..<close]
        let numbers = inner
            .split { $0 == "," || $0 == "/" || $0.isWhitespace }
            .compactMap { Double($0) }
        guard numbers.count >= 3 else { return nil }
        if numbers.count >= 4, numbers[3] <= 0.05 { return nil }
        let r = min(max(numbers[0] / 255.0, 0), 1)
        let g = min(max(numbers[1] / 255.0, 0), 1)
        let b = min(max(numbers[2] / 255.0, 0), 1)
        let luminance = 0.2126 * r + 0.7152 * g + 0.0722 * b
        return ArtifactPageTheme(red: r, green: g, blue: b, isDark: luminance < darkLuminanceThreshold)
    }
}

/// Mac 与 iOS 共用的沙箱 Artifact 预览视图：
/// - Mac 端不自绘顶栏，由外层原生单行 `NSToolbar` 承载标题、刷新与外部打开按钮，实现全窗沉浸体验；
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
        ZStack {
            ArtifactWebView(
                url: url,
                reloadToken: effectiveReloadToken,
                pageTitle: $pageTitle,
                isLoading: $isLoading,
                errorMessage: $errorMessage,
                onThemeChange: onThemeChange
            )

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

    public func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        context.coordinator.loadIfNeeded(url: url, reloadToken: reloadToken, in: webView)
        return webView
    }

    public func updateNSView(_ webView: WKWebView, context: Context) {
        context.coordinator.artifactBaseURL = url
        context.coordinator.onTheme = onThemeChange
        context.coordinator.loadIfNeeded(url: url, reloadToken: reloadToken, in: webView)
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
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        context.coordinator.loadIfNeeded(url: url, reloadToken: reloadToken, in: webView)
        return webView
    }

    public func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.artifactBaseURL = url
        context.coordinator.onTheme = onThemeChange
        context.coordinator.loadIfNeeded(url: url, reloadToken: reloadToken, in: webView)
    }
}
#endif

@MainActor
public final class ArtifactWebCoordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
    /// 读取网页主背景色的轻量脚本（优先 body，透明时回退 html 根元素）
    private static let themeColorProbeScript = """
    (() => {
      const bodyBg = document.body ? getComputedStyle(document.body).backgroundColor : '';
      const htmlBg = document.documentElement ? getComputedStyle(document.documentElement).backgroundColor : '';
      const isTransparent = (c) => !c || c === 'transparent' || c === 'rgba(0, 0, 0, 0)';
      return !isTransparent(bodyBg) ? bodyBg : htmlBg;
    })()
    """

    var artifactBaseURL: URL
    var onTheme: ((ArtifactPageTheme?) -> Void)?
    private let onTitle: (String?) -> Void
    private let onLoading: (Bool) -> Void
    private let onError: (String?) -> Void
    private var lastURL: URL?
    private var lastReloadToken = -1

    init(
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

    func loadIfNeeded(url: URL, reloadToken: Int, in webView: WKWebView) {
        guard lastURL != url || lastReloadToken != reloadToken else { return }
        lastURL = url
        lastReloadToken = reloadToken
        onLoading(true)
        onError(nil)
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        webView.load(request)
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        onLoading(false)
        onError(nil)
        onTitle(webView.title)
        guard onTheme != nil else { return }
        webView.evaluateJavaScript(Self.themeColorProbeScript) { [weak self] result, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let theme = (result as? String).flatMap(ArtifactPageTheme.parseCSSColor)
                self.onTheme?(theme)
            }
        }
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        guard (error as NSError).code != NSURLErrorCancelled else { return }
        onLoading(false)
        onError(error.localizedDescription)
    }

    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        guard (error as NSError).code != NSURLErrorCancelled else { return }
        onLoading(false)
        onError(error.localizedDescription)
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
