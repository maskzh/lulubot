import Foundation
import Testing

@Suite("设计令牌用法")
struct DesignTokenUsageTests {
    /// 仓库根目录（本文件位于 Tests/LuluBotCoreTests/）
    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    /// 需要检查的界面源码目录
    private static let uiDirectories = ["Sources/LuluBotDesign", "Sources/LuluBot", "Apps/iOS"]
    /// 唯一允许换算平台倍率的文件
    private static let tokenFile = "Sources/LuluBotDesign/DesignTokens.swift"
    /// iOS 平台缩放倍率（16 / 13，与 ChatFontSize.platformScale 同源）
    private static let iosPlatformScale: Double = 16.0 / 13.0
    /// iOS 浮层与消息图片最大宽度安全上限（全系 iPhone 可用屏宽内）
    private static let iosViewportWideLimit: Double = 340
    /// iOS 表格单元格最大宽度安全上限（小于 375pt iPhone 整屏宽）
    private static let iosTableCellWidthLimit: Double = 300
    /// iOS 375pt 窄屏下输入框文本可用宽度：屏宽扣掉底部区左右留白（2×20）、+ 按钮（44）、
    /// 与胶囊间距（10）、胶囊内输入框与发送按钮间距（7）、发送按钮（32）及其右内边距（6）、
    /// 输入框左缩进（17）与行内碎片边距（2×2）
    private static let iosNarrowComposerTextWidth: Double = 375 - 20 * 2 - 44 - 10 - 7 - 32 - 6 - 17 - 2 * 2
    /// iOS 微胶囊除标题外的固定占位：左右外留白（2×2）、左右内边距（9×2）、图标最大宽度（16）、图标与标题间距（5）
    private static let iosComposerPillFixedChrome: Double = 2 * 2 + 9 * 2 + 16 + 5
    /// 微胶囊右侧为输入光标与视觉呼吸预留的最小余量
    private static let iosComposerPillCursorReserve: Double = 16
    /// 常规 10 个 14pt 汉字加 2pt 测宽余量的标题宽度（保证 8~10 字文件名不被过早截断）
    private static let iosComposerPillTenCJKTitleWidth: Double = 10 * 14 + 2
    /// 禁止挂载 `.tint(BrandTheme.accent)` 的聊天根容器文件
    private static let chatRootContainerFiles: Set<String> = [
        "QuickEntryView.swift",
        "LuluBotiOSApp.swift",
        "BotListView.swift",
        "ChatViewController.swift"
    ]
    /// 禁止出现在 UI 目录的 SwiftUI 常驻循环动画 API
    private static let forbiddenLoopAnimations = [
        "TimelineView(.animation)",
        "repeatForever",
        "phaseAnimator"
    ]
    /// 允许直接调用 `NSEvent.addLocalMonitorForEvents` 的白名单文件
    private static let allowedLocalEventMonitorFiles: Set<String> = [
        "Sources/LuluBot/LuluBotApp.swift",
        "Sources/LuluBot/UI/DesignSystem.swift",
        "Sources/LuluBot/UI/HotKeyRecorder.swift",
        "Sources/LuluBot/UI/SelectionPopupController.swift",
        "Sources/LuluBotDesign/MacSheetPresenter.swift"
    ]
    /// 文本详情弹窗的统一入口文件（唯一允许直接构造 `TextDetailPopover` 的位置）
    private static let textDetailPopoverEntryFile = "Sources/LuluBotDesign/TextDetailPopover.swift"    /// 需要检查菜单实现的源码目录（SwiftPM 全部源码 + iOS App）
    private static let menuScanDirectories = ["Sources", "Apps/iOS"]
    /// SwiftUI `Menu { ... }` 构造
    private static let swiftUIMenuBracePattern = #"(?<![A-Za-z0-9_])Menu\s*\{"#
    /// SwiftUI `Menu(...)` 构造（不匹配文案里的「Menu (Esc)」等空格写法）
    private static let swiftUIMenuCallPattern = #"(?<![A-Za-z0-9_])Menu\("#
    /// SwiftUI 右键 / 长按菜单修饰符
    private static let swiftUIContextMenuPattern = #"\.contextMenu\b"#
    /// 列表左右滑（Swipe Actions）扫描目录
    private static let swipeScanDirectories = ["Sources/LuluBotDesign", "Apps/iOS"]
    /// 列表左右滑抽屉按钮禁止出现的图标写法
    private static let swipeForbiddenIconTokens = ["Label(", "systemImage:", "Image("]
    /// 列表左右滑抽屉按钮允许的 tint 来源前缀
    private static let swipeAllowedTintPrefix = "DS.SwipeAction."
    /// 品牌色与主按钮守卫的扫描目录（SwiftPM 全部源码 + iOS App）
    private static let brandColorScanDirectories = ["Sources", "Apps"]
    /// 唯一允许裸写 `.buttonStyle(.borderedProminent)` 的定义文件
    private static let brandProminentButtonDefinitionFile = "Sources/LuluBotDesign/DesignModifiers.swift"
    /// 灰阶守卫允许自绘拟物材质的文件（IM 来源贴纸、iOS 按住说话浮层）
    private static let grayscaleMaterialFiles: Set<String> = [
        "Sources/LuluBotDesign/UserMessageView.swift",
        "Apps/iOS/LuluBotiOS/ChatVoiceInput.swift"
    ]
    /// 禁止的灰阶写法：内联系统分级填充、`Color(white:)`、以字面量调透明度的黑白 / 前景灰（具名常量除外）
    private static let forbiddenGrayscalePatterns = [
        #"\.fill\.(primary|secondary|tertiary|quaternary|quinary)\b"#,
        #"Color\(white:"#,
        #"\b(primary|secondary|white|black|gray)\.opacity\((?!\s*(Self\.|[A-Za-z0-9]+Metrics\.|DS\.))"#
    ]
    /// 禁止在组件里直接写的系统彩色字面量（状态色只走 DS.StatusColor，图表色板走 BrandTheme.chartPalette）
    private static let forbiddenSystemHuePattern = #"(Color\.|[(:?,]\s*\.|return\s+\.)(red|orange|yellow|green|mint|teal|cyan|blue|indigo|purple|pink|brown)\b"#
    /// 禁止在组件里写死的 RGB 颜色字面量（颜色数值只能出现在 DesignTokens.swift 与 BrandPalette）
    private static let forbiddenRGBLiteralPattern = #"(Color\((\.sRGB, )?red:|NSColor\((srgbRed|red|calibratedRed|deviceRed):|UIColor\(red:|CGColor\(srgbRed:)\s*[0-9]"#
    /// 允许写死 RGB 的品牌插画定义文件（Lulu 像素形象调色板）
    private static let brandIllustrationFiles: Set<String> = ["Sources/LuluBotCore/Support/FawnFacePainter.swift"]
    /// 唯一允许裸写 `.tint(.gray)` 的中性按钮定义文件
    private static let neutralButtonDefinitionFile = "Sources/LuluBotDesign/DesignModifiers.swift"
    /// 禁止在组件里内联的尺寸数字（间距、内边距、圆角、字号、宽高、线宽须引用 DS 令牌或具名常量）
    private static let forbiddenInlineSizePatterns = [
        #"spacing: [1-9]"#,
        #"\.padding\(((\.[a-zA-Z]+|\[[^\]]*\]), )?[1-9]"#,
        #"cornerRadius: [1-9]"#,
        #"size: [1-9]"#,
        #"\.frame\((width|height|minWidth|maxWidth|minHeight|maxHeight): ([2-9]|[1-9][0-9])"#,
        #"lineWidth: [1-9]"#
    ]
    /// 禁止在组件里以字面量给颜色调透明度（`opacity(0)` 渐变透明端点除外，其余用令牌或具名常量）
    private static let forbiddenColorOpacityLiteralPattern = #"[A-Za-z_]\.opacity\(\s*(0\.[0-9]|[1-9])"#
    /// 禁止出现的系统强调色写法
    private static let forbiddenAccentColorToken = "Color.accentColor"

    /// 列表 / 卡片文字层级已收口到 DS.Typography 的文件
    private static let typographyTokenFiles = [
        "Apps/iOS/LuluBotiOS/BotListView.swift",
        "Sources/LuluBot/UI/SidebarRows.swift",
        "Sources/LuluBotDesign/ProjectComponents.swift",
        "Sources/LuluBotDesign/ProjectThreadRow.swift",
        "Sources/LuluBotDesign/ArtifactCards.swift",
        "Sources/LuluBotDesign/ArtifactCardView.swift",
        "Sources/LuluBotDesign/SearchResultRows.swift",
        "Sources/LuluBotDesign/ThreadSwitcher.swift",
        "Sources/LuluBotDesign/SubagentActivity.swift"
    ]
    /// 上述文件里禁止手写的 headline / subheadline 文字字体
    private static let handWrittenListFontPattern = #"\.font\(\.(headline|subheadline)\b|font:\s*\.(headline|subheadline)\b"#

    /// 枚举指定目录下所有 Swift 源码文件（返回相对路径与 URL）
    private static func swiftFiles(in directories: [String]) -> [(relativePath: String, url: URL)] {
        var result: [(String, URL)] = []
        for directory in directories {
            let base = Self.repoRoot.appendingPathComponent(directory)
            guard let files = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in files where url.pathExtension == "swift" {
                let relative = String(url.path.dropFirst(Self.repoRoot.path.count + 1))
                result.append((relative, url))
            }
        }
        return result
    }

    /// 枚举 UI 目录下所有 Swift 源码文件（返回相对路径与 URL）
    private static func uiSwiftFiles() -> [(relativePath: String, url: URL)] {
        swiftFiles(in: Self.uiDirectories)
    }

    /// 剥离单行中的 `//` 行尾注释，避免注释说明触发误报
    private static func stripLineComment(_ line: String) -> String {
        guard let range = line.range(of: "//") else { return line }
        return String(line[..<range.lowerBound])
    }

    /// 从 DesignTokens.swift 提取 `#if os(iOS)` 分支下指定常量的 `pt(...)` 基准点值
    private static func iosTokenBasePoints(named name: String, in source: String) -> Double? {
        let pattern = #"#if os\(iOS\)\s+public static let "# + NSRegularExpression.escapedPattern(for: name) + #": CGFloat = pt\(([0-9]+(?:\.[0-9]+)?)\)"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: source, range: NSRange(source.startIndex..., in: source)),
              let range = Range(match.range(at: 1), in: source) else {
            return nil
        }
        return Double(source[range])
    }

    @Test("平台倍率只在 DesignTokens.swift 换算，组件只引用具名令牌")
    func platformScaleOnlyInTokens() throws {
        var offenders: [String] = []
        for (relative, url) in Self.uiSwiftFiles() where relative != Self.tokenFile {
            let lines = try String(contentsOf: url, encoding: .utf8).components(separatedBy: .newlines)
            for (index, line) in lines.enumerated() {
                let code = Self.stripLineComment(line)
                if code.contains("platformScale") {
                    offenders.append("\(relative):\(index + 1)")
                }
            }
        }
        #expect(offenders.isEmpty, "组件里不要直接用平台倍率，改用 DS 令牌：\(offenders)")
    }

    @Test("iOS 视口容器宽度上限安全且 DS.Popover 行圆角严格同心派生")
    func iosViewportWidthCapsAndConcentricPopoverRadius() throws {
        let tokenURL = Self.repoRoot.appendingPathComponent(Self.tokenFile)
        let source = try String(contentsOf: tokenURL, encoding: .utf8)

        let popoverBase = try #require(Self.iosTokenBasePoints(named: "popoverWidth", in: source), "popoverWidth 应提供 #if os(iOS) 封顶定义")
        let imageBase = try #require(Self.iosTokenBasePoints(named: "imageMaxWidth", in: source), "imageMaxWidth 应提供 #if os(iOS) 封顶定义")
        let tableCellBase = try #require(Self.iosTokenBasePoints(named: "tableCellMaxWidth", in: source), "tableCellMaxWidth 应提供 #if os(iOS) 封顶定义")

        let iosPopoverWidth = (popoverBase * Self.iosPlatformScale).rounded()
        let iosImageMaxWidth = (imageBase * Self.iosPlatformScale).rounded()
        let iosTableCellMaxWidth = (tableCellBase * Self.iosPlatformScale).rounded()

        #expect(iosPopoverWidth <= Self.iosViewportWideLimit, "iOS popoverWidth (\(iosPopoverWidth)) 超出 \(Self.iosViewportWideLimit)pt 安全上限")
        #expect(iosImageMaxWidth <= Self.iosViewportWideLimit, "iOS imageMaxWidth (\(iosImageMaxWidth)) 超出 \(Self.iosViewportWideLimit)pt 安全上限")
        #expect(iosTableCellMaxWidth <= Self.iosTableCellWidthLimit, "iOS tableCellMaxWidth (\(iosTableCellMaxWidth)) 超出 \(Self.iosTableCellWidthLimit)pt 安全上限")

        #expect(
            source.contains("public static let rowCornerRadius: CGFloat = cornerRadius - containerPadding"),
            "DS.Popover.rowCornerRadius 必须由 cornerRadius - containerPadding 派生，保证双端数学同心"
        )
    }

    @Test("iOS 输入框微胶囊标题上限在 375pt 窄屏下不挤压发送按钮，且不截断常规 8~10 字文件名")
    func iosComposerPillTitleWidthFitsNarrowScreen() throws {
        let tokenURL = Self.repoRoot.appendingPathComponent(Self.tokenFile)
        let source = try String(contentsOf: tokenURL, encoding: .utf8)

        let base = try #require(
            Self.iosTokenBasePoints(named: "composerInlinePillMaxTitleWidth", in: source),
            "composerInlinePillMaxTitleWidth 应提供 #if os(iOS) 封顶定义"
        )
        let iosMaxTitleWidth = (base * Self.iosPlatformScale).rounded()
        let maxSafeTitleWidth = Self.iosNarrowComposerTextWidth
            - Self.iosComposerPillFixedChrome
            - Self.iosComposerPillCursorReserve

        #expect(
            iosMaxTitleWidth <= maxSafeTitleWidth,
            "iOS 微胶囊标题上限 (\(iosMaxTitleWidth)pt) 超出 375pt 窄屏安全宽度 \(maxSafeTitleWidth)pt，长文件名会挤压发送按钮"
        )
        #expect(
            iosMaxTitleWidth >= Self.iosComposerPillTenCJKTitleWidth,
            "iOS 微胶囊标题上限 (\(iosMaxTitleWidth)pt) 过窄，常规 8~10 字文件名会过早截断"
        )
    }

    @Test("UI 目录禁止绕过 pt() 手写 16/13 缩放比")
    func noManualPlatformScaleFractionInUI() throws {
        let regex = try NSRegularExpression(pattern: #"\b16(?:\.0)?\s*/\s*13(?:\.0)?\b"#)
        var offenders: [String] = []
        for (relative, url) in Self.uiSwiftFiles() {
            let lines = try String(contentsOf: url, encoding: .utf8).components(separatedBy: .newlines)
            for (index, line) in lines.enumerated() {
                let code = Self.stripLineComment(line)
                if regex.firstMatch(in: code, range: NSRange(code.startIndex..., in: code)) != nil {
                    offenders.append("\(relative):\(index + 1)")
                }
            }
        }
        #expect(offenders.isEmpty, "UI 目录禁止绕过 pt() 手写 16 / 13：\(offenders)")
    }

    @Test("UI 目录禁止 SwiftUI 常驻循环动画")
    func noPersistentSwiftUILoopAnimationsInUI() throws {
        var offenders: [String] = []
        for (relative, url) in Self.uiSwiftFiles() {
            let lines = try String(contentsOf: url, encoding: .utf8).components(separatedBy: .newlines)
            for (index, line) in lines.enumerated() {
                let code = Self.stripLineComment(line)
                if Self.forbiddenLoopAnimations.contains(where: { code.contains($0) }) {
                    offenders.append("\(relative):\(index + 1)")
                }
            }
        }
        #expect(offenders.isEmpty, "UI 目录禁止使用 SwiftUI 常驻循环动画（请改用 Core Animation）：\(offenders)")
    }

    @Test("聊天根容器禁止挂 .tint(BrandTheme.accent)")
    func noBrandTintOnChatRootContainers() throws {
        var offenders: [String] = []
        for (relative, url) in Self.uiSwiftFiles() where Self.chatRootContainerFiles.contains(url.lastPathComponent) {
            let lines = try String(contentsOf: url, encoding: .utf8).components(separatedBy: .newlines)
            for (index, line) in lines.enumerated() {
                let code = Self.stripLineComment(line)
                if code.contains(".tint(BrandTheme.accent)") {
                    offenders.append("\(relative):\(index + 1)")
                }
            }
        }
        #expect(offenders.isEmpty, "聊天根容器禁止挂 .tint(BrandTheme.accent)：\(offenders)")
    }

    @Test("NSEvent.addLocalMonitorForEvents 仅限白名单位置使用")
    func localEventMonitorRestrictedToWhitelist() throws {
        var offenders: [String] = []
        for (relative, url) in Self.uiSwiftFiles() where !Self.allowedLocalEventMonitorFiles.contains(relative) {
            let lines = try String(contentsOf: url, encoding: .utf8).components(separatedBy: .newlines)
            for (index, line) in lines.enumerated() {
                let code = Self.stripLineComment(line)
                if code.contains("NSEvent.addLocalMonitorForEvents") {
                    offenders.append("\(relative):\(index + 1)")
                }
            }
        }
        #expect(offenders.isEmpty, "Mac Sheet 遮罩关闭监听只能在 MacSheetPresenter.swift 统一实现，其余代码请用 macSheet（禁止散落 NSEvent.addLocalMonitorForEvents）：\(offenders)")
    }

    @Test("文本详情弹窗只能经统一入口（textDetailPopover / MacTextDetailSheet）展示")
    func textDetailPopoverOnlyThroughUnifiedEntry() throws {
        var offenders: [String] = []
        for (relative, url) in Self.uiSwiftFiles() where relative != Self.textDetailPopoverEntryFile {
            let lines = try String(contentsOf: url, encoding: .utf8).components(separatedBy: .newlines)
            for (index, line) in lines.enumerated() where Self.stripLineComment(line).contains("TextDetailPopover(") {
                offenders.append("\(relative):\(index + 1)")
            }
        }
        #expect(offenders.isEmpty, "点击查看原文类弹窗请用 .textDetailPopover(...) 或 MacTextDetailSheet.present(...)：\(offenders)")
    }

    /// 枚举菜单检查目录下的全部 Swift 源码
    private static func menuScanFiles() -> [(relativePath: String, url: URL)] {
        swiftFiles(in: Self.menuScanDirectories)
    }

    @Test("列表与卡片文字层级统一走 DS.Typography，不手写 headline / subheadline")
    func listTypographyUsesTokens() throws {
        var offenders: [String] = []
        for relative in Self.typographyTokenFiles {
            let url = Self.repoRoot.appendingPathComponent(relative)
            let lines = try String(contentsOf: url, encoding: .utf8).components(separatedBy: .newlines)
            for (index, line) in lines.enumerated() {
                let code = Self.stripLineComment(line)
                if code.range(of: Self.handWrittenListFontPattern, options: .regularExpression) != nil {
                    offenders.append("\(relative):\(index + 1)")
                }
            }
        }
        #expect(offenders.isEmpty, "请改用 DS.Typography 令牌：\(offenders)")
    }

    @Test("项目图标角标镂空缝隙令牌集中定义在 DesignTokens")
    func projectIconRimToken() throws {
        let tokenURL = Self.repoRoot.appendingPathComponent(Self.tokenFile)
        let source = try String(contentsOf: tokenURL, encoding: .utf8)
        #expect(source.contains("public static let stackedRimWidth: CGFloat = pt(1.5)"))
    }

    @Test("菜单统一走共享模型，禁止 SwiftUI Menu 与 .contextMenu")
    func noSwiftUIMenus() throws {
        let patterns = [
            Self.swiftUIMenuBracePattern,
            Self.swiftUIMenuCallPattern,
            Self.swiftUIContextMenuPattern
        ].compactMap { try? NSRegularExpression(pattern: $0) }
        var offenders: [String] = []
        for (relative, url) in Self.menuScanFiles() {
            let lines = try String(contentsOf: url, encoding: .utf8).components(separatedBy: .newlines)
            for (index, line) in lines.enumerated() {
                let code = Self.stripLineComment(line)
                for pattern in patterns where pattern.firstMatch(in: code, range: NSRange(code.startIndex..., in: code)) != nil {
                    offenders.append("\(relative):\(index + 1)")
                    break
                }
            }
        }
        #expect(offenders.isEmpty, "菜单请改用 LuluBotDesign 的 MenuModel 与原生渲染器（MenuModel.swift / NativeMenuButton / nativeContextActions）：\(offenders)")
    }

    /// 读取括号内参数文本（`start` 指向左括号之后），遇同层右括号结束
    private static func parenthesizedArgument(after start: String.Index, in code: String) -> String {
        var depth = 1
        var index = start
        var argument = ""
        while index < code.endIndex {
            let char = code[index]
            if char == "(" { depth += 1 }
            if char == ")" {
                depth -= 1
                if depth == 0 { break }
            }
            argument.append(char)
            index = code.index(after: index)
        }
        return argument
    }

    @Test("列表左右滑抽屉统一纯文字按钮，颜色只取 DS.SwipeAction 或 role: .destructive")
    func swipeActionsUsePlainTextAndSharedTokens() throws {
        var offenders: [String] = []
        for directory in Self.swipeScanDirectories {
            let base = Self.repoRoot.appendingPathComponent(directory)
            guard let files = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in files where url.pathExtension == "swift" {
                let relative = String(url.path.dropFirst(Self.repoRoot.path.count + 1))
                let lines = try String(contentsOf: url, encoding: .utf8).components(separatedBy: .newlines)
                var depth = 0
                for (index, line) in lines.enumerated() {
                    let code = Self.stripLineComment(line)
                    if depth == 0 {
                        guard code.contains(".swipeActions") else { continue }
                    }
                    // 统计花括号配对，确定当前 .swipeActions 代码块的起止行
                    let opens = code.filter { $0 == "{" }.count
                    let closes = code.filter { $0 == "}" }.count
                    if depth > 0 || code.contains(".swipeActions") {
                        for icon in Self.swipeForbiddenIconTokens where code.contains(icon) {
                            offenders.append("\(relative):\(index + 1) 禁止图标 \(icon)")
                        }
                        // 裸 .tint(...) 只允许引用 DS.SwipeAction
                        var searchRange = code.startIndex..<code.endIndex
                        let needle = ".tint("
                        while let range = code.range(of: needle, range: searchRange) {
                            let argument = Self.parenthesizedArgument(after: range.upperBound, in: code)
                            if !argument.contains(Self.swipeAllowedTintPrefix) {
                                offenders.append("\(relative):\(index + 1) 裸 .tint( 请改用 DS.SwipeAction")
                            }
                            searchRange = range.upperBound..<code.endIndex
                        }
                    }
                    depth = max(0, depth + opens - closes)
                }
            }
        }
        #expect(offenders.isEmpty, "列表左右滑抽屉按钮请用纯文字 Button 与 DS.SwipeAction / role: .destructive：\(offenders)")
    }
    @Test("内容内主按钮统一用 .brandProminentButtonStyle()，禁止裸写 .buttonStyle(.borderedProminent)")
    func brandProminentButtonsUseSharedEntry() throws {
        var offenders: [String] = []
        for (relative, url) in Self.swiftFiles(in: Self.brandColorScanDirectories)
            where relative != Self.brandProminentButtonDefinitionFile {
            let lines = try String(contentsOf: url, encoding: .utf8).components(separatedBy: .newlines)
            for (index, line) in lines.enumerated() where Self.stripLineComment(line).contains(".buttonStyle(.borderedProminent)") {
                offenders.append("\(relative):\(index + 1)")
            }
        }
        #expect(offenders.isEmpty, "内容内主按钮请改用 .brandProminentButtonStyle()：\(offenders)")
    }

    @Test("灰阶只走 DS 令牌与系统前景四档，禁止内联分级填充和字面量透明度")
    func grayscaleUsesTokens() throws {
        let regexes = try Self.forbiddenGrayscalePatterns.map { try NSRegularExpression(pattern: $0) }
        var offenders: [String] = []
        for (relative, url) in Self.uiSwiftFiles()
            where relative != Self.tokenFile && !Self.grayscaleMaterialFiles.contains(relative) {
            let lines = try String(contentsOf: url, encoding: .utf8).components(separatedBy: .newlines)
            for (index, line) in lines.enumerated() {
                let code = Self.stripLineComment(line)
                // 投影色不属于灰阶面
                if code.contains(".shadow(") || code.contains("color: .black.opacity(") { continue }
                let range = NSRange(code.startIndex..., in: code)
                if regexes.contains(where: { $0.firstMatch(in: code, range: range) != nil }) {
                    offenders.append("\(relative):\(index + 1)")
                }
            }
        }
        #expect(offenders.isEmpty, "灰阶请改用 DS.Surface / DS.Stroke 令牌或系统前景 .secondary/.tertiary/.quaternary：\(offenders)")
    }

    @Test("状态与提示色只走 DS.StatusColor，禁止直接写系统彩色")
    func systemHuesUseStatusTokens() throws {
        let regex = try NSRegularExpression(pattern: Self.forbiddenSystemHuePattern)
        var offenders: [String] = []
        for (relative, url) in Self.uiSwiftFiles() where relative != Self.tokenFile {
            let lines = try String(contentsOf: url, encoding: .utf8).components(separatedBy: .newlines)
            for (index, line) in lines.enumerated() {
                let code = Self.stripLineComment(line)
                if regex.firstMatch(in: code, range: NSRange(code.startIndex..., in: code)) != nil {
                    offenders.append("\(relative):\(index + 1)")
                }
            }
        }
        #expect(offenders.isEmpty, "状态 / 提示色请改用 DS.StatusColor（success / warning / error / info / destructive / notificationBadge 等）：\(offenders)")
    }

    @Test("颜色数值只在令牌里定义，组件禁止写死 RGB；中性按钮统一用 .neutralBorderedButtonStyle()")
    func colorLiteralsStayInTokens() throws {
        let regex = try NSRegularExpression(pattern: Self.forbiddenRGBLiteralPattern)
        var offenders: [String] = []
        for (relative, url) in Self.swiftFiles(in: Self.brandColorScanDirectories) where !Self.brandIllustrationFiles.contains(relative) {
            let lines = try String(contentsOf: url, encoding: .utf8).components(separatedBy: .newlines)
            for (index, line) in lines.enumerated() {
                let code = Self.stripLineComment(line)
                let hitsRGB = relative != Self.tokenFile && regex.firstMatch(in: code, range: NSRange(code.startIndex..., in: code)) != nil
                let hitsGrayTint = code.contains(".tint(.gray)") && relative != Self.neutralButtonDefinitionFile
                // 品牌色分量只允许在 BrandPalette 出现一次（令牌文件也不例外）
                let hitsBrandCopy = code.range(of: #"0\.69,\s*green:\s*0\.42"#, options: .regularExpression) != nil
                if hitsRGB || hitsGrayTint || hitsBrandCopy { offenders.append("\(relative):\(index + 1)") }
            }
        }
        #expect(offenders.isEmpty, "颜色数值请放进 DesignTokens.swift / BrandPalette，中性按钮请用 .neutralBorderedButtonStyle()：\(offenders)")
    }

    @Test("间距、内边距、圆角、字号、宽高、线宽与颜色透明度不在组件里内联数字，统一引用 DS 令牌")
    func inlineSizesUseTokens() throws {
        let regexes = try (Self.forbiddenInlineSizePatterns + [Self.forbiddenColorOpacityLiteralPattern]).map { try NSRegularExpression(pattern: $0) }
        var offenders: [String] = []
        for (relative, url) in Self.uiSwiftFiles()
            where relative != Self.tokenFile && !Self.grayscaleMaterialFiles.contains(relative) {
            let lines = try String(contentsOf: url, encoding: .utf8).components(separatedBy: .newlines)
            for (index, line) in lines.enumerated() {
                let code = Self.stripLineComment(line)
                let range = NSRange(code.startIndex..., in: code)
                if regexes.contains(where: { $0.firstMatch(in: code, range: range) != nil }) {
                    offenders.append("\(relative):\(index + 1)")
                }
            }
        }
        #expect(offenders.isEmpty, "尺寸请引用 DS.Spacing / DS.Radius / DS.FontSize / DS.Control / DS.Layout / DS.Stroke：\(offenders)")
    }

    @Test("禁止使用系统强调色 Color.accentColor，品牌色只走 BrandTheme 语义令牌")
    func noSystemAccentColor() throws {
        var offenders: [String] = []
        for (relative, url) in Self.swiftFiles(in: Self.brandColorScanDirectories) {
            let lines = try String(contentsOf: url, encoding: .utf8).components(separatedBy: .newlines)
            for (index, line) in lines.enumerated() where Self.stripLineComment(line).contains(Self.forbiddenAccentColorToken) {
                offenders.append("\(relative):\(index + 1)")
            }
        }
        #expect(offenders.isEmpty, "禁止使用 Color.accentColor，请改用 BrandTheme 语义令牌：\(offenders)")
    }
}
