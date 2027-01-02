import LuluBotClient
import LuluBotCore
import Observation
import SwiftUI

/// 制品卡片（Mac 与 iOS 共用）：网格为正方形圆角封面 + 标题（最多 2 行）+ 时间副标题；
/// 列表为通栏行（对标系统「文件」App）：左缩略图 + 单行标题与副标题，行间发丝分隔线
public struct ArtifactCard: View {
    public let entry: ArtifactEntry<ConversationModels>
    public let showsBotName: Bool
    public let layout: ArtifactLayout
    /// 列表行底部是否画分隔线（最后一行不画）
    public let showsSeparator: Bool

    public init(
        entry: ArtifactEntry<ConversationModels>,
        showsBotName: Bool,
        layout: ArtifactLayout = .grid,
        showsSeparator: Bool = true
    ) {
        self.entry = entry
        self.showsBotName = showsBotName
        self.layout = layout
        self.showsSeparator = showsSeparator
    }

    private var isList: Bool { layout == .list }

    private var meta: ArtifactMeta { entry.meta }
    private var presentation: ArtifactPresentation { ArtifactPresentation(kind: meta.kind) }

    public var body: some View {
        Group {
            if isList {
                listRow
            } else {
                VStack(alignment: .leading, spacing: DS.Spacing.md) {
                    cover
                        .frame(maxWidth: .infinity)
                        .aspectRatio(1, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: DS.Radius.xl, style: .continuous))
                        .hairlineBorder(cornerRadius: DS.Radius.xl)
                    VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                        Text(displayTitle)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                        subtitleText(.caption)
                    }
                }
            }
        }
        .contentShape(Rectangle())
    }

    /// 列表通栏行：缩略图 + 单行标题与副标题；分隔线从文字起点画到右缘，悬停整行铺浅灰底
    private var listRow: some View {
        HStack(spacing: DS.Spacing.xl) {
            cover
                .frame(width: DS.Layout.artifactListThumbSize, height: DS.Layout.artifactListThumbSize)
                .clipShape(RoundedRectangle(cornerRadius: DS.Radius.xs, style: .continuous))
                .hairlineBorder(cornerRadius: DS.Radius.xs)
            VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                Text(displayTitle)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                subtitleText(.footnote)
            }
            // 系统列表分隔线从文字起点画起（缩略图下方不画）
            .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
            Spacer(minLength: 0)
        }
        .padding(.vertical, DS.Spacing.md)
        .padding(.horizontal, DS.Spacing.xxl)
        .hoverRow(in: Rectangle())
        .overlay(alignment: .bottom) {
            if showsSeparator {
                ArtifactListSeparator()
            }
        }
    }

    private var displayTitle: String {
        meta.title.isEmpty ? meta.id : meta.title
    }

    private func subtitleText(_ font: Font) -> some View {
        Text(subtitle)
            .font(font)
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }

    /// 副标题：网格为「时间 · Bot」；列表为「类型[ · v版本] · 时长或大小 · 时间 · Bot」，窄屏截断时先丢 Bot 名
    private var subtitle: String {
        let parts: [String] = [
            isList ? kindWithVersion : nil,
            isList ? detailText : nil,
            ArtifactTimeFormat.shortStamp(meta.updatedAt),
            showsBotName ? meta.botName?.trimmingCharacters(in: .whitespacesAndNewlines) : nil,
        ].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.joined(separator: " · ")
    }

    /// 类型文案；存在多个版本时紧跟当前版本号
    private var kindWithVersion: String {
        meta.versions.count > 1 ? "\(presentation.kindLabel) · v\(meta.currentVersion)" : presentation.kindLabel
    }

    /// 列表副标题里的时长（视频）或文件大小（未知类型）；网页与图片没有这一项
    private var detailText: String? {
        guard let info = meta.currentVersionInfo else { return nil }
        switch presentation {
        case .video:
            return info.durationMs.flatMap { $0 > 0 ? ArtifactTimeFormat.durationText($0) : nil }
        case .file:
            return info.totalBytes > 0
                ? ByteCountFormatter.string(fromByteCount: Int64(info.totalBytes), countStyle: .file)
                : nil
        case .web, .image:
            return nil
        }
    }

    @ViewBuilder
    private var cover: some View {
        switch presentation {
        case .web:
            ArtifactWebCover(entry: entry, showsBadge: !isList)
        case .image:
            imageCover
        case .video:
            videoCover
        case .file:
            fileCover
        }
    }

    // MARK: - 三类已知内容封面

    /// 图片封面：按需加载内容图片，未加载/失败显示占位
    @ViewBuilder
    private var imageCover: some View {
        if let url = imageURL {
            ArtifactImageCover(remoteURL: url, serverId: entry.serverId)
        } else {
            placeholderCover(symbol: "photo", label: presentation.kindLabel)
        }
    }

    /// 视频封面：中性占位 + 中央播放图标 + 右下角时长
    private var videoCover: some View {
        ZStack {
            DS.Surface.artifactCoverFill
            Image(systemName: "play.fill")
                .font(isList ? .body : .largeTitle)
                .foregroundStyle(.secondary)
        }
        .overlay(alignment: .bottomTrailing) {
            if !isList, let durationMs = meta.currentVersionInfo?.durationMs, durationMs > 0 {
                Text(ArtifactTimeFormat.durationText(durationMs))
                    .font(.caption2.monospacedDigit().weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, DS.Spacing.sm)
                    .padding(.vertical, DS.Spacing.xxs)
                    .background(DS.Surface.mediaScrim, in: Capsule())
                    .padding(DS.Spacing.md)
            }
        }
    }

    /// 未知类型通用文件卡：类型图标 + 类型/大小角标，不显示成坏卡
    private var fileCover: some View {
        placeholderCover(symbol: presentation.symbolName, label: presentation.kindLabel)
            .overlay(alignment: .bottomTrailing) {
                if !isList, let bytes = meta.currentVersionInfo?.totalBytes, bytes > 0 {
                    badge(
                        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file),
                        background: DS.Surface.mediaScrim,
                        foreground: .white
                    )
                }
            }
    }

    private func placeholderCover(symbol: String, label: String) -> some View {
        ZStack {
            DS.Surface.artifactCoverFill
            Image(systemName: symbol)
                .font(isList ? .body : .largeTitle)
                .foregroundStyle(.tertiary)
        }
        .overlay(alignment: .topLeading) {
            if !isList {
                badge(label, background: DS.Surface.artifactBadgeFill, foreground: .secondary)
            }
        }
    }

    private func badge(_ text: String, background: Color, foreground: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(foreground)
            .padding(.horizontal, DS.Spacing.sm)
            .padding(.vertical, DS.Spacing.xxs)
            .background(background, in: Capsule())
            .padding(DS.Spacing.md)
    }

    private var imageURL: URL? {
        guard let ref = meta.fileReference() else { return nil }
        return entry.connection.session.resolveArtifactHTTPURL(for: ref)
    }

}

/// 制品列表外层排布（Mac 与 iOS 共用，条目与骨架共用）：网格按传入列定义排布，列表为行间无间距的单列竖排
public struct ArtifactLayoutContainer<Content: View>: View {
    public let layout: ArtifactLayout
    public let columns: [GridItem]
    public let content: Content

    public init(layout: ArtifactLayout, columns: [GridItem], @ViewBuilder content: () -> Content) {
        self.layout = layout
        self.columns = columns
        self.content = content()
    }

    public var body: some View {
        if layout == .list {
            LazyVStack(alignment: .leading, spacing: 0) { content }
        } else {
            LazyVGrid(columns: columns, spacing: DS.Spacing.lg) { content }
        }
    }
}

/// 制品封面加载模型（图片与网页封面共用）：
/// 首帧同步读取内存缓存、加载中保留已有图片、仅慢加载延迟显示进度指示，避免 loading 态秒切闪动
@MainActor
@Observable
public final class ArtifactCoverModel {
    /// 封面解码最大长边像素（图片与网页封面共用同一档位）
    public static let maxPixelSize = 600
    /// 加载耗时超过该阈值才显示进度指示，避免磁盘缓存快路径闪现 loading 态
    public static let progressDelay: Duration = .milliseconds(150)

    /// 最近一次加载得到的位图
    public private(set) var image: CGImage?
    /// 加载失败标记（失败时显示占位图标）
    public private(set) var didFail = false
    /// 是否显示进度指示（慢加载才会置为 true）
    public private(set) var showsProgress = false
    /// 加载代次：任务切换后丢弃过期结果，避免旧任务覆盖新图
    private var generation = 0

    public init(localURL: URL? = nil) {
        image = Self.cachedImage(for: localURL)
    }

    /// 同步读取已解码的内存缓存（纯内存查找，零磁盘 I/O）
    public static func cachedImage(for localURL: URL?) -> CGImage? {
        guard let localURL else { return nil }
        return PreviewImageCache.shared.cachedImage(for: localURL, maxPixelSize: maxPixelSize)
    }

    /// 执行一次加载：已有图片时不清空显示，慢加载才显示进度指示，完成后更新图片或失败态
    public func load(localURL: URL?, loader: @escaping @MainActor () async -> CGImage?) async {
        generation += 1
        let token = generation
        didFail = false
        showsProgress = false
        if image == nil {
            image = Self.cachedImage(for: localURL)
        }
        let indicator: Task<Void, Never>? = image == nil ? Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.progressDelay)
            guard !Task.isCancelled, let self, self.generation == token, self.image == nil else { return }
            self.showsProgress = true
        } : nil
        let decoded = await loader()
        indicator?.cancel()
        guard generation == token else { return }
        showsProgress = false
        guard !Task.isCancelled else { return }
        if let decoded {
            image = decoded
        } else if image == nil {
            didFail = true
        }
    }
}

/// 制品封面通用视图（Mac 与 iOS 共用）：统一正方形裁切、占位图标、角标与首帧缓存读取
private struct ArtifactCoverContent<Badge: View>: View {
    let taskID: String
    let localURL: URL?
    let failureSymbol: String
    let badge: Badge
    let loader: @MainActor () async -> CGImage?

    @State private var model = ArtifactCoverModel()

    init(
        taskID: String,
        localURL: URL?,
        failureSymbol: String,
        @ViewBuilder badge: () -> Badge,
        loader: @escaping @MainActor () async -> CGImage?
    ) {
        self.taskID = taskID
        self.localURL = localURL
        self.failureSymbol = failureSymbol
        self.badge = badge()
        self.loader = loader
    }

    var body: some View {
        let displayed = model.image ?? ArtifactCoverModel.cachedImage(for: localURL)
        Color.clear
            .overlay {
                ZStack {
                    if let displayed {
                        Image(decorative: displayed, scale: 1)
                            .resizable()
                            .scaledToFill()
                    } else if model.didFail {
                        Image(systemName: failureSymbol)
                            .font(.title2)
                            .foregroundStyle(.tertiary)
                    } else if model.showsProgress {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.secondary)
                    }
                }
            }
            .background(DS.Surface.artifactCoverFill)
            .clipped()
            .overlay(alignment: .bottomLeading) {
                badge
            }
            .task(id: taskID) {
                await model.load(localURL: localURL, loader: loader)
            }
    }
}

/// 网页制品真实封面：本地磁盘缓存 → 服务端共享封面 → 离屏快照三级路径
public struct ArtifactWebCover: View {
    public let entry: ArtifactEntry<ConversationModels>
    /// 是否在封面左下角叠加「类型 · 版本」角标（列表缩略图里不放）
    public let showsBadge: Bool

    public init(entry: ArtifactEntry<ConversationModels>, showsBadge: Bool = true) {
        self.entry = entry
        self.showsBadge = showsBadge
    }

    private var meta: ArtifactMeta { entry.meta }
    private var presentation: ArtifactPresentation { ArtifactPresentation(kind: meta.kind) }
    private var version: Int {
        if meta.currentVersion > 0 { return meta.currentVersion }
        return meta.versions.last?.version ?? 1
    }
    private var hasCover: Bool {
        meta.versionInfo(version)?.hasCover ?? false
    }
    private var coverURL: URL? {
        entry.connection.session.resolveArtifactCoverHTTPURL(for: meta, version: version)
    }
    private var localURL: URL? {
        guard let coverURL else { return nil }
        return ArtifactMediaCache.cachedLocalURL(for: coverURL, serverId: entry.serverId)
    }

    public var body: some View {
        ArtifactCoverContent(
            taskID: "\(entry.serverId)|\(meta.id)|\(version)|\(hasCover)",
            localURL: localURL,
            failureSymbol: "safari",
            badge: { if showsBadge { coverBadge } },
            loader: { await load(coverURL: coverURL, localURL: localURL) }
        )
    }

    private var coverBadgeText: String {
        if meta.versions.count > 1 {
            return "\(presentation.kindLabel) · v\(meta.currentVersion)"
        }
        return presentation.kindLabel
    }

    private var coverBadge: some View {
        Text(coverBadgeText)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, DS.Spacing.sm)
            .padding(.vertical, DS.Spacing.xxs)
            .background(DS.Surface.mediaScrim, in: Capsule())
            .padding(DS.Spacing.md)
    }

    private func load(coverURL: URL?, localURL: URL?) async -> CGImage? {
        guard let coverURL, let localURL else { return nil }
        // 1. 本地磁盘缓存命中：直接解码，绝不重复启动 WKWebView；服务端尚未记录封面时静默回传
        if FileManager.default.fileExists(atPath: localURL.path) {
            let decoded = await PreviewImageCache.shared.loadImage(
                for: localURL,
                maxPixelSize: ArtifactCoverModel.maxPixelSize,
                priority: .utility
            )
            guard !Task.isCancelled else { return nil }
            if let decoded {
                if !hasCover, let data = try? Data(contentsOf: localURL) {
                    entry.connection.session.uploadArtifactCoverIfNeeded(id: meta.id, version: version, data: data)
                }
                return decoded
            }
        }
        // 2. 服务端已有封面：直接下载到同一本地缓存路径并解码（0 次 WKWebView）
        if hasCover,
           let downloaded = await ArtifactMediaCache.localURL(for: coverURL, serverId: entry.serverId) {
            let decoded = await PreviewImageCache.shared.loadImage(
                for: downloaded,
                maxPixelSize: ArtifactCoverModel.maxPixelSize,
                priority: .utility
            )
            guard !Task.isCancelled else { return nil }
            if let decoded { return decoded }
        }
        // 3. 均未命中：离屏快照一次，写入本地磁盘缓存并后台静默回传服务端
        guard let webURL = entry.connection.session.resolveArtifactHTTPURL(for: meta.webReference(version: version)) else {
            return nil
        }
        guard let jpeg = await ArtifactWebCoverSnapshotter.shared.snapshot(
            url: webURL,
            serverId: entry.serverId,
            artifactId: meta.id,
            version: version
        ) else { return nil }
        // 即使视图已滚出屏幕被取消，也先落盘并静默回传，避免刚截好的封面被丢弃后重复截图
        guard let savedURL = try? ArtifactMediaCache.saveLocalData(jpeg, for: coverURL, serverId: entry.serverId) else {
            return nil
        }
        entry.connection.session.uploadArtifactCoverIfNeeded(id: meta.id, version: version, data: jpeg)
        guard !Task.isCancelled else { return nil }
        let decoded = await PreviewImageCache.shared.loadImage(
            for: savedURL,
            maxPixelSize: ArtifactCoverModel.maxPixelSize,
            priority: .utility
        )
        guard !Task.isCancelled else { return nil }
        return decoded
    }
}

/// 列表行分隔线：从文字起点画到行右缘（缩略图下方不画），同系统列表分隔线
private struct ArtifactListSeparator: View {
    var body: some View {
        DS.Stroke.listSeparator
            .frame(height: DS.Stroke.thin)
            .padding(.leading, DS.Spacing.xxl + DS.Layout.artifactListThumbSize + DS.Spacing.xl)
    }
}

/// 制品条目按钮样式：网格无反馈（同 plain）；列表按下时整行通栏铺中性灰底（不带圆角）
public struct ArtifactEntryButtonStyle: ButtonStyle {
    public let layout: ArtifactLayout

    public init(layout: ArtifactLayout) {
        self.layout = layout
    }

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label.background {
            if layout == .list, configuration.isPressed {
                Rectangle().fill(DS.Surface.pressedFill)
            }
        }
    }
}

/// 制品内容区内边距：网格左右留边；列表行自带左右内边距并通栏，只留底部
public struct ArtifactContentInsets: ViewModifier {
    public let layout: ArtifactLayout

    public init(layout: ArtifactLayout) {
        self.layout = layout
    }

    public func body(content: Content) -> some View {
        content
            .padding(.horizontal, layout == .list ? 0 : DS.Spacing.xxl)
            .padding(.bottom, DS.Spacing.xxxl)
    }
}

/// 加载中的骨架卡片：网格为封面加两根条，列表为与正式行同排布的缩略图块加两根条和分隔线
public struct ArtifactSkeletonCard: View {
    /// 网格骨架数量
    private static let gridCount = 6
    /// 列表骨架数量（一屏约能放这么多行）
    private static let listCount = 10

    public let layout: ArtifactLayout

    public init(layout: ArtifactLayout = .grid) {
        self.layout = layout
    }

    /// 指定布局下骨架卡片的数量
    public static func count(for layout: ArtifactLayout) -> Int {
        layout == .list ? listCount : gridCount
    }

    public var body: some View {
        if layout == .list {
            HStack(spacing: DS.Spacing.xl) {
                RoundedRectangle(cornerRadius: DS.Radius.xs, style: .continuous)
                    .fill(DS.Surface.placeholderFill)
                    .frame(width: DS.Layout.artifactListThumbSize, height: DS.Layout.artifactListThumbSize)
                textBars
                Spacer(minLength: 0)
            }
            .padding(.vertical, DS.Spacing.md)
            .padding(.horizontal, DS.Spacing.xxl)
            .overlay(alignment: .bottom) { ArtifactListSeparator() }
        } else {
            VStack(alignment: .leading, spacing: DS.Spacing.md) {
                RoundedRectangle(cornerRadius: DS.Radius.xl, style: .continuous)
                    .fill(DS.Surface.placeholderFill)
                    .aspectRatio(1, contentMode: .fit)
                textBars
            }
        }
    }

    private var textBars: some View {
        VStack(alignment: .leading, spacing: layout == .list ? DS.Spacing.xxs : DS.Spacing.md) {
            RoundedRectangle(cornerRadius: DS.Radius.xs, style: .continuous)
                .fill(DS.Surface.placeholderFill)
                .frame(height: DS.FontSize.lg)
                .frame(maxWidth: layout == .list ? DS.Layout.tableCellMinWidth : .infinity, alignment: .leading)
            RoundedRectangle(cornerRadius: DS.Radius.xs, style: .continuous)
                .fill(DS.Surface.subtleFill)
                .frame(width: DS.Layout.tableCellMinWidth / 2, height: DS.FontSize.xs)
        }
    }
}

/// 制品图片封面：按需下载可见卡片图片并后台降采样解码，加载中/失败显示占位而非坏图
public struct ArtifactImageCover: View {
    public let remoteURL: URL
    /// 所属服务器的稳定 ID，用于按服务隔离缓存
    public let serverId: String

    public init(remoteURL: URL, serverId: String) {
        self.remoteURL = remoteURL
        self.serverId = serverId
    }

    private var localURL: URL? {
        if remoteURL.isFileURL { return remoteURL }
        guard remoteURL.scheme == "http" || remoteURL.scheme == "https" else { return nil }
        return ArtifactMediaCache.cachedLocalURL(for: remoteURL, serverId: serverId)
    }

    public var body: some View {
        ArtifactCoverContent(
            taskID: "\(serverId)|\(remoteURL.absoluteString)",
            localURL: localURL,
            failureSymbol: "photo",
            badge: { EmptyView() }
        ) {
            guard let localURL = await ArtifactMediaCache.localURL(for: remoteURL, serverId: serverId) else {
                return nil
            }
            return await PreviewImageCache.shared.loadImage(
                for: localURL,
                maxPixelSize: ArtifactCoverModel.maxPixelSize,
                priority: .utility
            )
        }
    }
}

/// 制品列表空态（Mac 与 iOS 共用）：统一未连接、单服筛空、类型筛空与默认空态
public struct ArtifactEmptyStateView: View {
    public let hasConnections: Bool
    public let activeServerFilterId: String?
    public let selectedKind: ArtifactKindFilter
    public let disconnectedSymbol: String
    public let onConnectServer: (() -> Void)?

    public init(
        hasConnections: Bool,
        activeServerFilterId: String?,
        selectedKind: ArtifactKindFilter,
        disconnectedSymbol: String = ServerIcon.cloud.symbolName,
        onConnectServer: (() -> Void)? = nil
    ) {
        self.hasConnections = hasConnections
        self.activeServerFilterId = activeServerFilterId
        self.selectedKind = selectedKind
        self.disconnectedSymbol = disconnectedSymbol
        self.onConnectServer = onConnectServer
    }

    public var body: some View {
        if !hasConnections {
            ContentUnavailableView {
                Label(L("未连接服务端", "Not Connected"), systemImage: disconnectedSymbol)
            } description: {
                Text(L("连接服务端后查看制品。", "Connect a server to view artifacts."))
            } actions: {
                if let onConnectServer {
                    Button(L("连接服务端", "Connect Server"), action: onConnectServer)
                        .brandProminentButtonStyle()
                }
            }
        } else if activeServerFilterId != nil {
            ContentUnavailableView(
                L("暂无制品", "No Artifacts"),
                systemImage: "line.3.horizontal.decrease.circle",
                description: Text(L("切换筛选查看其他服务端", "Switch filter to view other servers"))
            )
        } else if selectedKind != .all {
            ContentUnavailableView(
                L("暂无\(selectedKind.title)", "No \(selectedKind.title)"),
                systemImage: selectedKind.symbolName,
                description: Text(L("切换筛选查看其他类型", "Switch filter to view other types"))
            )
        } else {
            ContentUnavailableView(
                L("暂无制品", "No Artifacts"),
                systemImage: "square.grid.2x2",
                description: Text(L("Bot 生成的网页、图片和视频会显示在这里。", "Web pages, images, and videos from Bots appear here."))
            )
        }
    }
}

/// 制品卡片右键 / 长按菜单（Mac 与 iOS 共用）
@MainActor
public enum ArtifactCardMenu {
    public static func model(
        for entry: ArtifactEntry<ConversationModels>,
        onOpen: @escaping @MainActor () -> Void,
        onOpenWebVersion: @escaping @MainActor (Int) -> Void,
        onDelete: @escaping @MainActor () -> Void
    ) -> MenuModel {
        let presentation = ArtifactPresentation(kind: entry.meta.kind)
        var elements: [MenuElement] = [
            .action(
                title: presentation == .web ? L("打开预览", "Open Preview") : L("打开", "Open"),
                icon: .systemImage(presentation.symbolName),
                handler: onOpen
            ),
        ]
        if presentation == .web {
            if entry.meta.versions.count > 1 {
                let versionElements = entry.meta.versions
                    .sorted { $0.version > $1.version }
                    .map { item in
                        MenuElement.action(
                            title: "v\(item.version) · \(item.createdAt.formatted(date: .abbreviated, time: .shortened))"
                        ) {
                            onOpenWebVersion(item.version)
                        }
                    }
                elements.append(.submenu(
                    title: L("历史版本", "Version History"),
                    icon: .systemImage("clock.arrow.circlepath"),
                    elements: versionElements
                ))
            }
            elements.append(.action(title: L("复制链接", "Copy Link"), icon: .systemImage("link")) {
                copyToPasteboard(entry.meta.canonicalURLString)
                entry.connection.session.toast = L("已复制网页链接", "Link Copied")
            })
        }
        elements.append(.separator)
        elements.append(.action(title: L("删除", "Delete"), icon: .systemImage("trash"), role: .destructive, handler: onDelete))
        return MenuModel(elements: elements)
    }
}

public extension View {
    /// 制品删除二次确认弹窗（Mac 与 iOS 制品网格共用）
    func artifactDeleteAlert(pendingDelete: Binding<ArtifactEntry<ConversationModels>?>) -> some View {
        alert(
            L("删除制品？", "Delete Artifact?"),
            isPresented: Binding(
                get: { pendingDelete.wrappedValue != nil },
                set: { if !$0 { pendingDelete.wrappedValue = nil } }
            ),
            presenting: pendingDelete.wrappedValue
        ) { entry in
            Button(L("删除", "Delete"), role: .destructive) {
                entry.connection.session.perform(.deleteArtifact(id: entry.meta.id))
                pendingDelete.wrappedValue = nil
            }
            Button(L("取消", "Cancel"), role: .cancel) {
                pendingDelete.wrappedValue = nil
            }
        } message: { entry in
            Text(L("将永久删除「\(entry.meta.title)」及其全部历史版本。", "Permanently delete \"\(entry.meta.title)\" and all its versions."))
        }
    }
}

/// 全局搜索结果中的制品行（Mac 侧栏与 iOS 搜索 Tab 共用）：类型图标 + 标题 + 类型 / Bot 摘要
public struct ArtifactSearchRow: View {
    public let kind: String
    public let title: String
    public let subtitle: String

    public init(entry: ArtifactEntry<ConversationModels>) {
        let presentation = ArtifactPresentation(kind: entry.meta.kind)
        let parts: [String] = [
            presentation.kindLabel,
            entry.meta.botName?.trimmingCharacters(in: .whitespacesAndNewlines),
        ].compactMap { $0 }.filter { !$0.isEmpty }
        self.init(
            kind: entry.meta.kind,
            title: entry.meta.title.isEmpty ? entry.meta.id : entry.meta.title,
            subtitle: parts.joined(separator: " · ")
        )
    }

    /// 供行高测量或预览使用的纯展示数据初始化
    public init(kind: String, title: String, subtitle: String) {
        self.kind = kind
        self.title = title
        self.subtitle = subtitle
    }

    public var body: some View {
        HStack(spacing: DS.Spacing.lg) {
            Image(systemName: ArtifactPresentation(kind: kind).symbolName)
                .font(.callout.weight(.medium))
                .foregroundStyle(.secondary)
                .frame(width: DS.Avatar.md, height: DS.Avatar.md)
                .background(DS.Surface.infoBadgeFill, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
            VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                Text(title)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
    }
}
