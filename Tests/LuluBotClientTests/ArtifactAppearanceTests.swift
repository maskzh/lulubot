#if os(macOS)
import AppKit
import Foundation
import LuluBotCore
import LuluBotDesign
import Testing
import WebKit

@MainActor
@Suite("Mac Artifact 窗口与 WKWebView 明暗主题同步")
struct ArtifactAppearanceTests {
    private let lightPageTheme = ArtifactPageTheme(red: 1, green: 1, blue: 1, isDark: false)
    private let darkPageTheme = ArtifactPageTheme(red: 15.0 / 255.0, green: 23.0 / 255.0, blue: 42.0 / 255.0, isDark: true)

    @Test("外观方案解析：与系统一致时不锁死 window.appearance，相反时仅覆写标题栏并保护内容区")
    func resolvesWindowAppearancePlan() {
        // 无页面主题（冷启动 / 加载失败 / 透明页面）
        let emptyLight = ArtifactWindowAppearancePlan.resolve(appIsDark: false, pageTheme: nil)
        #expect(emptyLight.windowAppearanceName == nil)
        #expect(emptyLight.pinsContentToAppAppearance == false)
        #expect(emptyLight.pageTheme == nil)

        // 页面明暗与系统一致：窗口与内容区都不覆写，避免锁死外观继承链
        let matchedLight = ArtifactWindowAppearancePlan.resolve(appIsDark: false, pageTheme: lightPageTheme)
        #expect(matchedLight.windowAppearanceName == nil)
        #expect(matchedLight.pinsContentToAppAppearance == false)
        #expect(matchedLight.pageTheme == lightPageTheme)

        let matchedDark = ArtifactWindowAppearancePlan.resolve(appIsDark: true, pageTheme: darkPageTheme)
        #expect(matchedDark.windowAppearanceName == nil)
        #expect(matchedDark.pinsContentToAppAppearance == false)
        #expect(matchedDark.pageTheme == darkPageTheme)

        // 浅色系统 + 固定深色页面：仅覆写窗口 Chrome 为深色，内容区回绑系统浅色
        let darkPageInLightApp = ArtifactWindowAppearancePlan.resolve(appIsDark: false, pageTheme: darkPageTheme)
        #expect(darkPageInLightApp.windowAppearanceName == .darkAqua)
        #expect(darkPageInLightApp.pinsContentToAppAppearance == true)

        // 深色系统 + 固定浅色页面：仅覆写窗口 Chrome 为浅色，内容区回绑系统深色
        let lightPageInDarkApp = ArtifactWindowAppearancePlan.resolve(appIsDark: true, pageTheme: lightPageTheme)
        #expect(lightPageInDarkApp.windowAppearanceName == .aqua)
        #expect(lightPageInDarkApp.pinsContentToAppAppearance == true)
    }

    @Test("NSWindow 与子 WKWebView：覆写标题栏外观不会污染 WKWebView，动态切换明暗实时生效")
    func decouplesWindowChromeFromWebViewAppearance() throws {
        let light = try #require(NSAppearance(named: .aqua))
        let dark = try #require(NSAppearance(named: .darkAqua))

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        let contentView = NSView(frame: window.contentLayoutRect)
        let webView = ArtifactWKWebView(frame: contentView.bounds)
        contentView.addSubview(webView)
        window.contentView = contentView

        // 场景 1：浅色系统下打开固定暗色页 -> 标题栏深色、WKWebView 仍保持浅色
        _ = ArtifactWindowAppearancePlan.apply(to: window, appAppearance: light, pageTheme: darkPageTheme)
        #expect(window.appearance?.name == .darkAqua)
        #expect(ArtifactWindowAppearancePlan.isDark(window.effectiveAppearance) == true)
        #expect(ArtifactWindowAppearancePlan.isDark(webView.effectiveAppearance) == false)

        // 场景 2：动态切到深色系统 -> 窗口释放覆写，WKWebView 切到深色（不再卡死）
        _ = ArtifactWindowAppearancePlan.apply(to: window, appAppearance: dark, pageTheme: darkPageTheme)
        #expect(window.appearance == nil)
        #expect(contentView.appearance == nil)

        // 场景 3：深色系统下打开固定浅色页 -> 标题栏浅色、WKWebView 保持深色
        _ = ArtifactWindowAppearancePlan.apply(to: window, appAppearance: dark, pageTheme: lightPageTheme)
        #expect(window.appearance?.name == .aqua)
        #expect(ArtifactWindowAppearancePlan.isDark(window.effectiveAppearance) == false)
        #expect(ArtifactWindowAppearancePlan.isDark(webView.effectiveAppearance) == true)

        // 场景 4：加载新页 / 进入错误页重置（pageTheme == nil）-> 恢复系统动态底色与默认外观
        _ = ArtifactWindowAppearancePlan.apply(to: window, appAppearance: dark, pageTheme: nil)
        #expect(window.appearance == nil)
        #expect(contentView.appearance == nil)
        #expect(window.backgroundColor == .windowBackgroundColor)
    }

    @Test("完整闭环：自适应 prefers-color-scheme 页面在动态切换浅色/深色时窗口与 WKWebView 同步更新，不被 window.appearance 锁死")
    func adaptsWKWebViewAndWindowChromeDynamically() async throws {
        let light = try #require(NSAppearance(named: .aqua))
        let dark = try #require(NSAppearance(named: .darkAqua))

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        let contentView = NSView(frame: window.contentLayoutRect)
        window.contentView = contentView

        var currentAppAppearance = light
        var currentPageTheme: ArtifactPageTheme?
        var observedThemes: [ArtifactPageTheme?] = []

        @MainActor
        func applyCurrentAppearance() {
            _ = ArtifactWindowAppearancePlan.apply(
                to: window,
                appAppearance: currentAppAppearance,
                pageTheme: currentPageTheme
            )
            // 模拟 NSApp.effectiveAppearance 在无头单测中向下传递给窗口
            if window.appearance == nil {
                window.appearance = currentAppAppearance
            }
        }

        let coordinator = ArtifactWebCoordinator(
            artifactBaseURL: URL(string: "http://127.0.0.1/a/theme-test/")!,
            onTitle: { _ in },
            onLoading: { _ in },
            onError: { _ in },
            onTheme: { theme in
                currentPageTheme = theme
                observedThemes.append(theme)
                applyCurrentAppearance()
            }
        )

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        coordinator.configure(userContentController: config.userContentController)
        let webView = ArtifactWKWebView(frame: contentView.bounds, configuration: config)
        webView.navigationDelegate = coordinator
        webView.uiDelegate = coordinator
        webView.onEffectiveAppearanceChange = { [weak coordinator, weak webView] in
            guard let coordinator, let webView else { return }
            coordinator.handleEffectiveAppearanceChange(in: webView)
        }
        contentView.addSubview(webView)
        defer {
            coordinator.tearDown(userContentController: config.userContentController)
        }

        // 1. 浅色冷启动加载自适应页面
        applyCurrentAppearance()
        let html = """
        <!doctype html>
        <html>
          <head>
            <meta name="color-scheme" content="light dark">
            <style>
              body { margin: 0; background-color: rgb(255, 255, 255); color: rgb(17, 24, 39); }
              @media (prefers-color-scheme: dark) {
                body { background-color: rgb(15, 23, 42); color: rgb(248, 250, 252); }
              }
            </style>
          </head>
          <body>Theme Test</body>
        </html>
        """
        webView.loadHTMLString(html, baseURL: URL(string: "http://127.0.0.1/a/theme-test/"))

        let initialMatched = await waitUntil(timeout: .seconds(5)) {
            observedThemes.last??.isDark == false
        }
        #expect(initialMatched, "浅色外观下应探测出浅色背景，当前记录：\(observedThemes)")
        #expect(ArtifactWindowAppearancePlan.isDark(window.effectiveAppearance) == false)
        #expect(ArtifactWindowAppearancePlan.isDark(webView.effectiveAppearance) == false)

        // 2. 动态切换到深色外观 -> 网页 @media (prefers-color-scheme: dark) 应实时响应并同步更新窗口与底色
        currentAppAppearance = dark
        applyCurrentAppearance()
        let darkMatched = await waitUntil(timeout: .seconds(5)) {
            observedThemes.last??.isDark == true
        }
        #expect(darkMatched, "切换到深色外观后应重测出深色背景，当前记录：\(observedThemes)")
        #expect(ArtifactWindowAppearancePlan.isDark(window.effectiveAppearance) == true)
        #expect(ArtifactWindowAppearancePlan.isDark(webView.effectiveAppearance) == true)
        #expect(webView.underPageBackgroundColor != .windowBackgroundColor)

        // 3. 再次动态切回浅色外观 -> 窗口与网页应同步切回浅色
        currentAppAppearance = light
        applyCurrentAppearance()
        let backToLightMatched = await waitUntil(timeout: .seconds(5)) {
            observedThemes.last??.isDark == false
        }
        #expect(backToLightMatched, "切回浅色外观后应重测出浅色背景，当前记录：\(observedThemes)")
        #expect(ArtifactWindowAppearancePlan.isDark(window.effectiveAppearance) == false)
        #expect(ArtifactWindowAppearancePlan.isDark(webView.effectiveAppearance) == false)
    }

    @Test("网页内部 JS 主动切换深浅色时自动同步窗口标题栏，且不污染 WKWebView 的系统外观")
    func syncsWindowChromeOnInPageThemeToggle() async throws {
        let light = try #require(NSAppearance(named: .aqua))

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        let contentView = NSView(frame: window.contentLayoutRect)
        window.contentView = contentView

        var currentPageTheme: ArtifactPageTheme?
        let coordinator = ArtifactWebCoordinator(
            artifactBaseURL: URL(string: "http://127.0.0.1/a/toggle-test/")!,
            onTitle: { _ in },
            onLoading: { _ in },
            onError: { _ in },
            onTheme: { theme in
                currentPageTheme = theme
                _ = ArtifactWindowAppearancePlan.apply(to: window, appAppearance: light, pageTheme: theme)
                if window.appearance == nil {
                    window.appearance = light
                }
            }
        )

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        coordinator.configure(userContentController: config.userContentController)
        let webView = ArtifactWKWebView(frame: contentView.bounds, configuration: config)
        webView.navigationDelegate = coordinator
        webView.uiDelegate = coordinator
        contentView.addSubview(webView)
        defer {
            coordinator.tearDown(userContentController: config.userContentController)
        }

        window.appearance = light
        let html = """
        <!doctype html>
        <html>
          <body style="background-color: rgb(255, 255, 255);">Toggle Test</body>
        </html>
        """
        webView.loadHTMLString(html, baseURL: URL(string: "http://127.0.0.1/a/toggle-test/"))

        let loadedLight = await waitUntil(timeout: .seconds(5)) {
            currentPageTheme?.isDark == false
        }
        #expect(loadedLight)

        // 模拟用户在网页内点击「暗色模式」按钮
        _ = try await webView.evaluateJavaScript("document.body.style.backgroundColor = 'rgb(15, 23, 42)';")

        let switchedDark = await waitUntil(timeout: .seconds(5)) {
            currentPageTheme?.isDark == true
        }
        #expect(switchedDark, "网页通过 JS 切换为深色后应自动更新标题栏主题")
        #expect(ArtifactWindowAppearancePlan.isDark(window.effectiveAppearance) == true)
        #expect(ArtifactWindowAppearancePlan.isDark(webView.effectiveAppearance) == false)
    }

    @Test("CSS 颜色解析支持 rgb/rgba 与 CSS Color 4 color(srgb)")
    func parsesModernCSSColors() {
        let srgbDark = ArtifactPageTheme.parseCSSColor("color(srgb 0.06 0.09 0.16)")
        #expect(srgbDark?.isDark == true)
        let srgbLight = ArtifactPageTheme.parseCSSColor("color(srgb 0.97 0.98 0.99)")
        #expect(srgbLight?.isDark == false)
        #expect(ArtifactPageTheme.parseCSSColor("color(srgb 0 0 0 / 0)") == nil)
    }

    @Test("沉浸式窗口样式配置：内容铺满顶部、隐藏标题与分割线、保留窗口标题且不影响明暗同步")
    func configuresImmersiveWindowChromeWithoutRegressingAppearanceSync() throws {
        let light = try #require(NSAppearance(named: .aqua))
        let dark = try #require(NSAppearance(named: .darkAqua))

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 520),
            styleMask: ArtifactWindowChrome.styleMask,
            backing: .buffered,
            defer: false
        )
        window.title = "demo-artifact"
        window.subtitle = "v3"
        ArtifactWindowChrome.configure(window)

        let toolbar = NSToolbar(identifier: "ArtifactChromeTestToolbar")
        toolbar.displayMode = .iconOnly
        window.toolbar = toolbar

        #expect(window.styleMask.contains(.fullSizeContentView))
        #expect(window.titleVisibility == .hidden)
        #expect(window.titlebarAppearsTransparent == true)
        #expect(window.titlebarSeparatorStyle == .none)
        #expect(window.toolbarStyle == .unifiedCompact)
        #expect(window.title == "demo-artifact")
        #expect(window.subtitle.isEmpty)

        // 校验内容区与 WKWebView 在全高沉浸窗口下仍严格遵守明暗解耦方案
        let contentView = NSView(frame: window.frame)
        let webView = ArtifactWKWebView(frame: contentView.bounds)
        contentView.addSubview(webView)
        window.contentView = contentView

        _ = ArtifactWindowAppearancePlan.apply(to: window, appAppearance: light, pageTheme: darkPageTheme)
        #expect(window.appearance?.name == .darkAqua)
        #expect(ArtifactWindowAppearancePlan.isDark(window.effectiveAppearance) == true)
        #expect(ArtifactWindowAppearancePlan.isDark(webView.effectiveAppearance) == false)

        _ = ArtifactWindowAppearancePlan.apply(to: window, appAppearance: dark, pageTheme: darkPageTheme)
        #expect(window.appearance == nil)
        #expect(contentView.appearance == nil)
    }

    @Test("网页向下滚动时上报顶部渐隐虚化进度，回到顶部时归零")
    func reportsScrollProgressForTopFadeOverlay() async throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: ArtifactWindowChrome.styleMask,
            backing: .buffered,
            defer: false
        )
        ArtifactWindowChrome.configure(window)
        let contentView = NSView(frame: window.frame)
        window.contentView = contentView

        var latestProgress: Double = -1
        var finished = false
        let coordinator = ArtifactWebCoordinator(
            artifactBaseURL: URL(string: "http://127.0.0.1/a/scroll-test/")!,
            onTitle: { _ in finished = true },
            onLoading: { _ in },
            onError: { _ in },
            onTheme: nil,
            onScrollProgress: { progress in
                latestProgress = progress
            }
        )

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        coordinator.configure(userContentController: config.userContentController)
        let webView = ArtifactWKWebView(frame: contentView.bounds, configuration: config)
        webView.navigationDelegate = coordinator
        webView.uiDelegate = coordinator
        contentView.addSubview(webView)
        defer {
            coordinator.tearDown(userContentController: config.userContentController)
        }

        let html = """
        <!doctype html>
        <html>
          <head><title>Scroll Test</title></head>
          <body style="margin:0; height: 2400px; background:#fff;">Top Content</body>
        </html>
        """
        webView.loadHTMLString(html, baseURL: URL(string: "http://127.0.0.1/a/scroll-test/"))

        let loaded = await waitUntil(timeout: .seconds(5)) { finished && latestProgress == 0 }
        #expect(loaded, "初始位于顶部时滚动进度应为 0，实际：\(latestProgress)")

        _ = try await webView.evaluateJavaScript("window.scrollTo(0, 120);")
        let scrolled = await waitUntil(timeout: .seconds(5)) { latestProgress >= 0.99 }
        #expect(scrolled, "向下滚动超过阈值后虚化进度应达到 1，实际：\(latestProgress)")

        _ = try await webView.evaluateJavaScript("window.scrollTo(0, 0);")
        let returnedTop = await waitUntil(timeout: .seconds(5)) { latestProgress == 0 }
        #expect(returnedTop, "滚回顶部后虚化进度应归零，实际：\(latestProgress)")
    }

    /// 轮询等待异步 WebKit 渲染与回调完成
    private func waitUntil(timeout: Duration, condition: @MainActor () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(30))
        }
        return condition()
    }
}
#endif
