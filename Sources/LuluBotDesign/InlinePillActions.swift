import Foundation
import LuluBotCore

/// 已发送气泡里内联胶囊的交互（Mac 与 iOS 共用）：点按做什么、菜单有哪些项、悬停提示什么。
/// 各端只把它渲染成自己的触发方式与菜单（Mac 点击 / 悬停 / 右键，iOS 点按 / 长按）
public struct InlinePillActions: Equatable {
    /// 点按胶囊的默认操作
    public enum Primary: Equatable {
        /// 打开文件或网页（经环境 `openURL`，各端决定 Quick Look、下载或交给浏览器）
        case open(URL)
        /// 跳到被引用的原消息
        case jumpToQuote(TranscriptJumpTarget)
        /// 弹出文本型胶囊的原文
        case showText
    }

    /// 右键 / 长按菜单项
    public enum MenuItem: Equatable {
        case viewText
        case copyText(String)
        case quickLook(URL)
        case openInDefaultApp(URL)
        case revealInFinder(URL)
        case openInBrowser(URL)
        case copyPath(String)

        public var title: String {
            switch self {
            case .viewText: L("查看原文", "View Full Text")
            case .copyText: L("拷贝原文", "Copy Text")
            case .quickLook: L("快速查看", "Quick Look")
            case .openInDefaultApp: L("在默认应用中打开", "Open in Default App")
            case .revealInFinder: L("在访达中显示", "Reveal in Finder")
            case .openInBrowser: L("在浏览器中打开", "Open in Browser")
            case .copyPath: L("拷贝路径", "Copy Path")
            }
        }

        public var systemImage: String {
            switch self {
            case .viewText: "text.quote"
            case .copyText, .copyPath: "doc.on.doc"
            case .quickLook: "eye"
            case .openInDefaultApp: "arrow.up.forward.square"
            case .revealInFinder: "folder"
            case .openInBrowser: "safari"
            }
        }
    }

    public let token: InlineToken
    public let primary: Primary?
    public let menuItems: [MenuItem]
    /// 悬停提示（Mac tooltip）
    public let helpText: String

    /// 可点按的胶囊才显示链接光标与悬停加深
    public var isInteractive: Bool { primary != nil }

    /// - Parameters:
    ///   - reachableFilePaths: 后台预探测的本地文件可达性（nil 时回退内存缓存，绝不在主线程查磁盘）
    ///   - hasFileLocationActions: 是否注入了「在默认应用中打开 / 在访达中显示」（只有 Mac）
    @MainActor
    public init(token: InlineToken, reachableFilePaths: Set<String>?, hasFileLocationActions: Bool) {
        self.token = token
        let url = token.openURL
        let isReachable: Bool = {
            guard let url else { return false }
            if token.kind == .url { return true }
            if let reachableFilePaths { return reachableFilePaths.contains(url.path) }
            return MediaMetadataCache.shared.cachedReachablePaths(from: [url.path]).reachable.contains(url.path)
        }()

        if let url {
            primary = .open(url)
        } else if let target = token.quoteJumpTarget {
            primary = .jumpToQuote(target)
        } else if token.previewableDetailText != nil {
            primary = .showText
        } else {
            primary = nil
        }

        var items: [MenuItem] = []
        if let text = token.previewableDetailText {
            items += [.viewText, .copyText(text)]
        }
        if let url {
            if url.isFileURL, isReachable {
                items.append(.quickLook(url))
                if hasFileLocationActions {
                    items += [.openInDefaultApp(url), .revealInFinder(url)]
                }
            } else if !url.isFileURL {
                items.append(.openInBrowser(url))
            }
            items.append(.copyPath(url.isFileURL ? url.path : url.absoluteString))
        }
        menuItems = items

        helpText = url != nil && !isReachable
            ? L("原文件已移动或删除", "Original file was moved or deleted")
            : (token.detail ?? token.title)
    }
}

/// 执行胶囊操作所需的外部能力（由 SwiftUI 环境注入，原生视图只调用）
@MainActor
public struct InlinePillActionHandler {
    public var openURL: (URL) -> Void
    public var jumpToQuote: (TranscriptJumpTarget) -> Void
    /// 弹出原文：传入被点的胶囊视图作为弹窗锚点（Mac 用它定位 popover，iOS 交给 SwiftUI sheet）
    public var showText: (InlineToken, TranscriptPlatformView) -> Void
    public var fileLocationActions: FileLocationActions?

    public init(
        openURL: @escaping (URL) -> Void = { _ in },
        jumpToQuote: @escaping (TranscriptJumpTarget) -> Void = { _ in },
        showText: @escaping (InlineToken, TranscriptPlatformView) -> Void = { _, _ in },
        fileLocationActions: FileLocationActions? = nil
    ) {
        self.openURL = openURL
        self.jumpToQuote = jumpToQuote
        self.showText = showText
        self.fileLocationActions = fileLocationActions
    }

    public func performPrimary(_ actions: InlinePillActions, from view: TranscriptPlatformView) {
        switch actions.primary {
        case .open(let url): openURL(url)
        case .jumpToQuote(let target): jumpToQuote(target)
        case .showText: showText(actions.token, view)
        case nil: break
        }
    }

    public func perform(_ item: InlinePillActions.MenuItem, token: InlineToken, from view: TranscriptPlatformView) {
        switch item {
        case .viewText: showText(token, view)
        case .copyText(let text), .copyPath(let text): copyToPasteboard(text)
        case .quickLook(let url), .openInBrowser(let url): openURL(url)
        case .openInDefaultApp(let url): fileLocationActions?.open(url)
        case .revealInFinder(let url): fileLocationActions?.reveal(url)
        }
    }
}

extension InlinePillActions {
    /// 把胶囊菜单项转成共享菜单模型：Mac 与 iOS 用同一份定义构建原生菜单
    @MainActor
    func menuModel(perform: @escaping @MainActor (MenuItem) -> Void) -> MenuModel {
        MenuModel(elements: menuItems.map { item in
            .action(title: item.title, icon: .systemImage(item.systemImage)) {
                perform(item)
            }
        })
    }
}
