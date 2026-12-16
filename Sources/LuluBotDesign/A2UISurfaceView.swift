import A2UICore
import A2UISwiftUI
import BasicCatalog
import BasicCatalogSwiftUI
import LuluBotCore
import SwiftUI

/// 管理单个 BotSurface 对应的官方 A2UI MessageProcessor 与 SurfaceViewModel 生命周期
@MainActor
final class A2UISurfaceController: ObservableObject {
    @Published private(set) var viewModel: SurfaceViewModel?
    @Published private(set) var renderError: String?

    var onAction: ((String, [String: A2UIValue]?, [String: A2UIValue]?) -> Void)?

    private var processor: MessageProcessor?
    private let actionBridge = SurfaceActionBridge()
    private var loadedSurfaceId: String?
    private var loadedUpdatedAt: Date?
    private var loadedComponents: [[String: A2UIValue]]?
    private var loadedData: [String: A2UIValue]?

    init() {
        actionBridge.onEvent = { [weak self] surfaceID, name, context in
            guard let self else { return }
            let currentData = self.processor?.getRendererDataModel(surfaceID: surfaceID)
                .flatMap { A2UIValue.decodeObject(from: $0) }
            self.onAction?(name, context, currentData)
        }
        actionBridge.onError = { [weak self] message in
            self?.renderError = message
        }
    }

    /// 当卡片内容或更新时间变化时重建官方 SurfaceViewModel；用户本地交互期间不重建以保留输入状态
    func sync(surface: BotSurface) {
        if loadedSurfaceId == surface.id,
           loadedUpdatedAt == surface.updatedAt,
           loadedComponents == surface.components,
           loadedData == surface.data,
           viewModel != nil {
            return
        }

        processor?.dispose()
        renderError = nil

        let nextProcessor = MessageProcessor(
            catalogs: [BasicCatalog.makeCatalog(version: .v10), LuluA2UIExtensions.schemaCatalog],
            actionHandler: actionBridge,
            validationConfig: ValidationConfig(protocolVersion: .v10)
        )
        processor = nextProcessor

        do {
            let envelopeData = try surface.makeCreateSurfaceEnvelopeData()
            let messages = try AgentToRendererMessage.parseAll(from: envelopeData, protocolVersion: .v10)
            nextProcessor.process(messages: messages)
            viewModel = nextProcessor.surfaceGroupModel[surface.id]
            if viewModel == nil, renderError == nil {
                renderError = L("卡片渲染失败：未生成视图模型", "Card render failed: missing surface model")
            }
        } catch {
            viewModel = nil
            renderError = error.localizedDescription
        }

        loadedSurfaceId = surface.id
        loadedUpdatedAt = surface.updatedAt
        loadedComponents = surface.components
        loadedData = surface.data
    }

    isolated deinit {
        processor?.dispose()
    }
}

/// 将官方 A2UICore 的 ActionHandling 回调桥接到主线程闭包
private final class SurfaceActionBridge: ActionHandling, @unchecked Sendable {
    var onEvent: (@MainActor (String, String, [String: A2UIValue]?) -> Void)?
    var onError: (@MainActor (String) -> Void)?

    func handle(action: ResolvedAction, from surfaceID: String) {
        guard case .event(let name, let rawContext, _) = action.identity else { return }
        let context = rawContext.flatMap { A2UIValue.decodeObject(from: $0) }
        Task { @MainActor [weak self] in
            self?.onEvent?(surfaceID, name, context)
        }
    }

    func handle(error: RendererError, from surfaceID: String) {
        let message = error.readableMessage
        Task { @MainActor [weak self] in
            self?.onError?(message)
        }
    }
}

/// 按卡片 ID 缓存复用 A2UISurfaceController（Mac 与 iOS 共用）：
/// 避免每次进入含多张卡片的会话时在主线程重复重建 MessageProcessor 与 Schema 校验；配合预热做到进入即零延迟
@MainActor
enum A2UISurfaceControllerCache {
    /// 最多缓存的卡片控制器数量（超出按 LRU 淘汰）
    private static let capacity = 64
    private static var storage = BoundedCache<String, A2UISurfaceController>(capacity: capacity)
    /// 按连接作用域隔离后台预热任务，避免多服同时到达快照时互相取消预热
    private static var prewarmTasks: [String: Task<Void, Never>] = [:]

    /// 取得并同步卡片对应的控制器（命中且内容未变时直接复用，零开销）
    static func controller(for surface: BotSurface) -> A2UISurfaceController {
        if let existing = storage[surface.id] {
            existing.sync(surface: surface)
            return existing
        }
        let created = A2UISurfaceController()
        created.sync(surface: surface)
        storage[surface.id] = created
        return created
    }

    /// 供测试确认指定卡片是否已预热进缓存
    static func hasCachedController(for surfaceId: String) -> Bool {
        storage[surfaceId] != nil
    }

    /// 后台空闲时在主线程逐张预建卡片控制器，避免一次性阻塞首帧
    static func prewarm(_ surfaces: [BotSurface], scope: String = "default") {
        guard !surfaces.isEmpty else { return }
        prewarmTasks[scope]?.cancel()
        prewarmTasks[scope] = Task(priority: .utility) { @MainActor in
            for surface in surfaces {
                guard !Task.isCancelled else { return }
                _ = controller(for: surface)
                await Task.yield()
            }
        }
    }
}

/// 官方 A2UISwiftUI.Surface 的薄封装，用于底部阻塞面板与对话流内联卡片共用渲染
struct A2UISurfaceView: View {
    let surface: BotSurface
    var isInteractive: Bool = true
    /// 是否按内容自适应宽度（对话流内联卡片启用，底部 Dock 保持撑满）
    var fitContentWidth: Bool = false
    let onAction: (String, [String: A2UIValue]?, [String: A2UIValue]?) -> Void

    /// 从共享缓存取得控制器：首帧即为卡片实际高度，且再次进入同一会话时零重建开销
    @ObservedObject private var controller: A2UISurfaceController

    init(
        surface: BotSurface,
        isInteractive: Bool = true,
        fitContentWidth: Bool = false,
        onAction: @escaping (String, [String: A2UIValue]?, [String: A2UIValue]?) -> Void
    ) {
        self.surface = surface
        self.isInteractive = isInteractive
        self.fitContentWidth = fitContentWidth
        self.onAction = onAction
        let cached = A2UISurfaceControllerCache.controller(for: surface)
        cached.onAction = onAction
        _controller = ObservedObject(wrappedValue: cached)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let vm = controller.viewModel, vm.rootNode != nil {
                LuluA2UICatalog.makeSurface(viewModel: vm)
                    .a2uiButtonStyle(LuluA2UIButtonStyle())
                    .a2uiTextFieldStyle(LuluA2UITextFieldStyle())
                    .a2uiCardStyle(LuluA2UICardStyle())
                    .environment(\.luluA2UIFitContentWidth, fitContentWidth)
                    .frame(maxWidth: fitContentWidth ? nil : .infinity, alignment: .leading)
                    .disabled(!isInteractive)
                    .opacity(isInteractive ? 1 : 0.85)
            } else if let error = controller.renderError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.system(size: A2UIMetrics.bodyFontSize))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: fitContentWidth ? nil : .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: fitContentWidth ? nil : .infinity, alignment: .leading)
        .onAppear { controller.onAction = onAction }
        .onChange(of: surface) { _, next in
            controller.onAction = onAction
            controller.sync(surface: next)
        }
    }
}

/// 对话流中的内联 A2UI 卡片视图（blocking 活跃态、interactive 持续可交互、resolved / dismissed 只读留痕统一共用）
public struct InlineA2UISurfaceCard: View {
    /// 卡片外观：消息流里是实心底 + 细描边；放进玻璃浮层时不画底，由浮层提供玻璃
    public enum Chrome {
        case inline
        case bare
    }

    let surface: BotSurface
    var chrome: Chrome = .inline
    /// 历史归档卡片只读渲染：内容照常展示，动作按钮禁用
    var isReadOnly: Bool = false
    /// blocking 活跃卡片右上角关闭（不回答）回调，nil 时不显示关闭按钮
    var onDismiss: (() -> Void)? = nil
    let onAction: (String, [String: A2UIValue]?, [String: A2UIValue]?) -> Void

    /// 仅供布局测试回传标题栏实时尺寸，生产路径始终为 nil
    private let onHeaderSize: ((CGSize) -> Void)?

    public init(
        surface: BotSurface,
        chrome: Chrome = .inline,
        isReadOnly: Bool = false,
        onDismiss: (() -> Void)? = nil,
        onAction: @escaping (String, [String: A2UIValue]?, [String: A2UIValue]?) -> Void
    ) {
        self.init(
            surface: surface,
            chrome: chrome,
            isReadOnly: isReadOnly,
            showsFullContent: false,
            onDismiss: onDismiss,
            onHeaderSize: nil,
            onAction: onAction
        )
    }

    init(
        surface: BotSurface,
        chrome: Chrome = .inline,
        isReadOnly: Bool = false,
        showsFullContent: Bool,
        onDismiss: (() -> Void)? = nil,
        onHeaderSize: ((CGSize) -> Void)? = nil,
        onAction: @escaping (String, [String: A2UIValue]?, [String: A2UIValue]?) -> Void
    ) {
        self.surface = surface
        self.chrome = chrome
        self.isReadOnly = isReadOnly
        self.onDismiss = onDismiss
        self.onHeaderSize = onHeaderSize
        self.onAction = onAction
        self.showsFullContent = showsFullContent
    }

    @Environment(\.colorScheme) private var colorScheme
    /// 弹出层里的完整卡片（可折叠卡片在对话里只显示标题区块）
    private let showsFullContent: Bool
    /// 可折叠卡片点击标题区块后弹出完整内容（不在对话里原地展开，行高不随交互变化）
    @State private var isDetailPresented = false

    /// Header 与分割线及正文区的纵向间距
    private static let sectionSpacing: CGFloat = DS.Spacing.lg
    /// 状态角标字号
    private static let badgeFontSize: CGFloat = DS.FontSize.xs
    /// 状态角标图标字号
    private static let badgeIconSize: CGFloat = DS.FontSize.xs
    /// 折叠指示箭头字号
    private static let chevronIconSize: CGFloat = DS.FontSize.xs
    /// 折叠指示箭头固定占位边长
    private static let chevronFrameSize: CGFloat = DS.FontSize.lg
    /// 右上角紧凑关闭按钮热区直径
    private static let dismissButtonSize: CGFloat = DS.Control.smallIconButtonSize
    /// 右上角关闭图标字号
    private static let dismissIconFontSize: CGFloat = DS.FontSize.xs
    /// 原地更新判定阈值（秒），避免创建与更新同秒误判
    private static let updatedBadgeThreshold: TimeInterval = 1

    /// 已提交、等 Bot 处理时整张卡片禁用，避免重复提交；历史归档卡片一律只读
    private var isInteractive: Bool {
        !isReadOnly && surface.status == .active && !surface.isAwaitingBot
    }

    /// 已提交或已取消的内联卡片折叠为标题区块，点击弹出完整内容（浮层裸态与活跃可交互卡片不折叠）
    static func isCollapsible(surface: BotSurface, chrome: Chrome) -> Bool {
        chrome == .inline && (surface.status != .active || surface.isAwaitingBot)
    }

    private var isCollapsible: Bool {
        Self.isCollapsible(surface: surface, chrome: chrome)
    }

    /// 当前是否处于折叠收起态
    private var isCollapsed: Bool {
        isCollapsible && !showsFullContent
    }

    /// 是否展示分割线与正文内容
    private var showsContent: Bool {
        !isCollapsed
    }

    private var showsDismissButton: Bool {
        surface.mode == .blocking && surface.status == .active && onDismiss != nil
    }

    /// 标题文案：折叠态卡片无标题时兜底展示「交互卡片」，保证折叠头清晰可读
    static func headerTitle(for surface: BotSurface, chrome: Chrome) -> String? {
        if let title = surface.title, !title.isEmpty {
            return title
        }
        return isCollapsible(surface: surface, chrome: chrome) ? L("交互卡片", "Interactive Card") : nil
    }

    private var displayTitle: String? {
        Self.headerTitle(for: surface, chrome: chrome)
    }

    private var hasHeader: Bool {
        displayTitle != nil || statusBadge != nil || showsDismissButton || isCollapsible
    }

    /// 是否按内容自适应宽度（Mac 内联卡片自适应，iOS 窄屏与底部浮层始终撑满可用宽度）
    private var fitsContentWidth: Bool {
        #if os(iOS)
        false
        #else
        chrome != .bare
        #endif
    }

    /// 卡片最小宽度（撑满模式与容器同宽；可折叠内联卡片锁定上限宽度，确保折叠与展开态横向尺寸零跳动）
    private var minCardWidth: CGFloat {
        if !fitsContentWidth {
            return .infinity
        }
        return isCollapsible ? A2UIMetrics.inlineCardMaxWidth : A2UIMetrics.inlineCardMinWidth
    }

    /// 卡片最大宽度
    private var maxCardWidth: CGFloat {
        fitsContentWidth ? max(minCardWidth, A2UIMetrics.inlineCardMaxWidth) : .infinity
    }

    private var horizontalPadding: CGFloat {
        chrome == .inline ? A2UIMetrics.inlineCardPaddingH : 0
    }

    private var verticalPadding: CGFloat {
        chrome == .inline ? A2UIMetrics.inlineCardPaddingV : 0
    }

    /// 标题栏底部内边距：内联卡片折叠与展开态保持一致，裸态浮层保留与分割线的间距
    private var headerBottomPadding: CGFloat {
        chrome == .inline ? verticalPadding : Self.sectionSpacing
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: A2UIMetrics.inlineCardCornerRadius, style: .continuous)
        InlineCardSectionLayout(
            hasHeader: hasHeader,
            minWidth: minCardWidth,
            maxWidth: maxCardWidth
        ) {
            if hasHeader {
                if let onHeaderSize {
                    headerSection.onGeometryChange(for: CGSize.self) { $0.size } action: { onHeaderSize($0) }
                } else {
                    headerSection
                }
            }
            if showsContent {
                if hasHeader {
                    Rectangle()
                        .fill(headerDividerColor)
                        .frame(height: 1)
                        .padding(.horizontal, horizontalPadding)
                }
                A2UISurfaceView(
                    surface: surface,
                    isInteractive: isInteractive,
                    fitContentWidth: fitsContentWidth && !isCollapsible,
                    onAction: onAction
                )
                .padding(.horizontal, horizontalPadding)
                .padding(.top, hasHeader ? Self.sectionSpacing : verticalPadding)
                .padding(.bottom, verticalPadding)
            }
        }
        .modifier(InlineCardChrome(chrome: chrome, shape: shape, fill: cardSurfaceFill, border: cardBorderColor))
        .transcriptDetail(
            isPresented: $isDetailPresented,
            width: A2UIMetrics.detailPopoverWidth,
            maxHeight: A2UIMetrics.detailPopoverMaxHeight
        ) {
            // 详情里的完整卡片：不画卡片底色与描边，背景由 popover / sheet 提供
            InlineA2UISurfaceCard(surface: surface, chrome: .bare, isReadOnly: isReadOnly, showsFullContent: true, onAction: onAction)
        }
    }

    /// 干净轻盈的表面底色（与 SubagentActivityPanel 等原生面板统一，亮/暗双模式无灰晕）
    private var cardSurfaceFill: Color {
        colorScheme == .dark ? Color.white.opacity(0.045) : Color.primary.opacity(0.028)
    }

    /// 精致 1px 细描边
    private var cardBorderColor: Color {
        colorScheme == .dark ? Color.white.opacity(0.10) : DS.Stroke.subtleBorder
    }

    private var headerDividerColor: Color {
        colorScheme == .dark ? Color.white.opacity(0.09) : A2UIMetrics.headerDividerColor
    }


    @ViewBuilder
    private var headerSection: some View {
        let bottomPadding = headerBottomPadding
        if isCollapsed {
            // 与 iOS 一致：系统按钮按下时文字变暗，不加悬停底色
            Button {
                isDetailPresented = true
            } label: {
                // 提交内容换行时箭头相对整块上下居中，不跟标题行走
                HStack(alignment: .center, spacing: DS.Spacing.sm) {
                    VStack(alignment: .leading, spacing: DS.Spacing.sm) {
                        headerRow
                        submissionList
                    }
                    Image(systemName: "chevron.right")
                        .font(.system(size: Self.chevronIconSize, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: Self.chevronFrameSize, height: Self.chevronFrameSize)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, horizontalPadding)
                .padding(.top, verticalPadding)
                .padding(.bottom, bottomPadding)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(L("查看卡片内容", "Show card details"))
        } else {
            headerRow
                .padding(.horizontal, horizontalPadding)
                .padding(.top, verticalPadding)
                .padding(.bottom, bottomPadding)
        }
    }

    /// 折叠卡片直接列出提交内容（「标题：值」），不必点开看
    @ViewBuilder
    private var submissionList: some View {
        let fields = surface.submissionSummary
        if !fields.isEmpty {
            VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                ForEach(Array(fields.enumerated()), id: \.offset) { _, field in
                    (field.label.map { Text("\($0)\(L("：", ": "))").foregroundStyle(.secondary) } ?? Text(""))
                        + Text(field.value).foregroundStyle(.primary)
                }
            }
            .font(.subheadline)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var headerRow: some View {
        HStack(alignment: .center, spacing: DS.Spacing.sm) {
            if let title = displayTitle {
                Text(title)
                    .font(.system(size: A2UIMetrics.headerTitleSize, weight: .semibold))
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                    .lineLimit(2)
            }
            Spacer(minLength: DS.Spacing.md)
            if let badge = statusBadge {
                HStack(spacing: DS.Spacing.xs) {
                    if let symbol = badge.symbol {
                        Image(systemName: symbol)
                            .font(.system(size: Self.badgeIconSize, weight: .semibold))
                    }
                    Text(badge.label)
                        .font(.system(size: Self.badgeFontSize, weight: .medium))
                }
                .fixedSize()
                .foregroundStyle(badge.color)
                .padding(.horizontal, DS.Spacing.md)
                .padding(.vertical, DS.Spacing.xxs)
                .background(badge.background, in: Capsule())
                .overlay {
                    Capsule().strokeBorder(badge.borderColor, lineWidth: DS.Stroke.thin)
                }
            } else if showsDismissButton, let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: Self.dismissIconFontSize, weight: .medium))
                        .frame(width: Self.dismissButtonSize, height: Self.dismissButtonSize)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .hoverIconButton()
                .help(L("不回答", "Dismiss"))
                .accessibilityLabel(L("不回答", "Dismiss"))
            }
        }
    }

    /// 「已提交」角标：动作名是给 Bot 看的标识，不展示给用户
    private var submittedBadge: (label: String, symbol: String?, color: Color, background: Color, borderColor: Color) {
        (
            L("已提交", "Submitted"),
            "checkmark.circle.fill",
            BrandTheme.accent,
            BrandTheme.accent.opacity(colorScheme == .dark ? 0.18 : 0.12),
            BrandTheme.accent.opacity(colorScheme == .dark ? 0.30 : 0.22)
        )
    }

    private var statusBadge: (label: String, symbol: String?, color: Color, background: Color, borderColor: Color)? {
        // 折叠卡片直接列出提交内容，不再挂「已提交」角标
        if isCollapsed, surface.status != .dismissed { return nil }
        switch surface.status {
        case .active:
            if surface.isAwaitingBot {
                return submittedBadge
            }
            if surface.updatedAt.timeIntervalSince(surface.createdAt) > Self.updatedBadgeThreshold {
                return (
                    L("已更新", "Updated"),
                    nil,
                    .secondary,
                    colorScheme == .dark ? Color.white.opacity(0.08) : Color.primary.opacity(0.055),
                    colorScheme == .dark ? Color.white.opacity(0.12) : Color.primary.opacity(0.08)
                )
            }
            return nil
        case .resolved:
            return submittedBadge
        case .dismissed:
            return (
                L("已取消", "Dismissed"),
                "xmark.circle.fill",
                .secondary,
                colorScheme == .dark ? Color.white.opacity(0.08) : Color.primary.opacity(0.055),
                colorScheme == .dark ? Color.white.opacity(0.12) : Color.primary.opacity(0.08)
            )
        }
    }
}

/// 内联卡片自适应宽度布局：先按正文内容自然尺寸确定宽度（钳制在 [minWidth, maxWidth]），再让 Header 与分割线精准对齐该宽度；
/// 借助 `Layout.Cache` 复用 `sizeThatFits` 测量结果到 `placeSubviews`，消除重复遍历整棵卡片树。
private struct InlineCardSectionLayout: Layout {
    let hasHeader: Bool
    let minWidth: CGFloat
    let maxWidth: CGFloat

    struct Cache {
        var proposalWidth: CGFloat?
        var hasCachedProposal = false
        var fittedWidth: CGFloat = 0
        var itemSizes: [CGSize] = []
        var totalSize: CGSize = .zero
    }

    func makeCache(subviews: Subviews) -> Cache { Cache() }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        cache.hasCachedProposal = false
        cache.itemSizes.removeAll(keepingCapacity: true)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        guard !subviews.isEmpty else { return .zero }
        if cache.hasCachedProposal, cache.proposalWidth == proposal.width, cache.itemSizes.count == subviews.count {
            return cache.totalSize
        }

        // 先按不限宽量出内容的自然宽度（含操作区的 Column 只在定宽后才撑满），再收进上限
        let availableMax = min(proposal.width ?? maxWidth, maxWidth)
        let effectiveMin = min(minWidth, availableMax)

        if hasHeader, subviews.count == 3 {
            let header = subviews[0]
            let divider = subviews[1]
            let content = subviews[2]

            let fittedWidth: CGFloat
            if effectiveMin >= availableMax {
                // 撑满可用宽度（iOS 窄屏 / 底部浮层）：跳过 .unspecified 试探测量，避免整棵卡片树排版两遍
                fittedWidth = availableMax
            } else {
                let contentIdeal = content.sizeThatFits(.unspecified)
                let headerIdeal = header.sizeThatFits(.unspecified)
                fittedWidth = min(
                    availableMax,
                    max(effectiveMin, contentIdeal.width, min(headerIdeal.width, availableMax))
                )
            }

            let finalProposal = ProposedViewSize(width: fittedWidth, height: nil)
            let headerSize = header.sizeThatFits(finalProposal)
            let dividerSize = divider.sizeThatFits(finalProposal)
            let contentSize = content.sizeThatFits(finalProposal)
            let totalHeight = headerSize.height + dividerSize.height + contentSize.height
            let total = CGSize(width: fittedWidth, height: totalHeight)
            cache = Cache(
                proposalWidth: proposal.width,
                hasCachedProposal: true,
                fittedWidth: fittedWidth,
                itemSizes: [headerSize, dividerSize, contentSize],
                totalSize: total
            )
            return total
        }

        let content = subviews[0]
        let fittedWidth: CGFloat
        if effectiveMin >= availableMax {
            fittedWidth = availableMax
        } else {
            let contentIdeal = content.sizeThatFits(.unspecified)
            fittedWidth = min(availableMax, max(effectiveMin, contentIdeal.width))
        }
        let contentSize = content.sizeThatFits(ProposedViewSize(width: fittedWidth, height: nil))
        let total = CGSize(width: fittedWidth, height: contentSize.height)
        cache = Cache(
            proposalWidth: proposal.width,
            hasCachedProposal: true,
            fittedWidth: fittedWidth,
            itemSizes: [contentSize],
            totalSize: total
        )
        return total
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        let canReuseCache = cache.hasCachedProposal
            && cache.itemSizes.count == subviews.count
            && abs(cache.fittedWidth - bounds.width) <= 0.5
        var y = bounds.minY
        let itemProposal = ProposedViewSize(width: bounds.width, height: nil)
        for (index, subview) in subviews.enumerated() {
            let size = canReuseCache ? cache.itemSizes[index] : subview.sizeThatFits(itemProposal)
            subview.place(at: CGPoint(x: bounds.minX, y: y), proposal: ProposedViewSize(width: bounds.width, height: size.height))
            y += size.height
        }
    }
}

/// 按外观给卡片加底色、裁切与描边（bare 由外层玻璃浮层负责）
private struct InlineCardChrome: ViewModifier {
    let chrome: InlineA2UISurfaceCard.Chrome
    let shape: RoundedRectangle
    let fill: Color
    let border: Color

    func body(content: Content) -> some View {
        switch chrome {
        case .inline:
            content
                .background(fill, in: shape)
                .clipShape(shape)
                .hairlineBorder(cornerRadius: A2UIMetrics.inlineCardCornerRadius, color: border)
        case .bare:
            content
        }
    }
}

/// 等待用户作答的 blocking 卡片：以 Liquid Glass 浮层叠在输入框正上方（输入框保留，仍可直接打字回复）；
/// 作答或关闭后卡片转为 resolved / dismissed，回到消息流按时间线内联显示
public struct BlockingSurfaceDock: View {
    let surfaces: [BotSurface]
    let onDismiss: (BotSurface) -> Void
    let onAction: (BotSurface, String, [String: A2UIValue]?, [String: A2UIValue]?) -> Void

    public init(
        surfaces: [BotSurface],
        onDismiss: @escaping (BotSurface) -> Void,
        onAction: @escaping (BotSurface, String, [String: A2UIValue]?, [String: A2UIValue]?) -> Void
    ) {
        self.surfaces = surfaces
        self.onDismiss = onDismiss
        self.onAction = onAction
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DS.Spacing.section) {
                ForEach(surfaces) { surface in
                    InlineA2UISurfaceCard(surface: surface, chrome: .bare, onDismiss: { onDismiss(surface) }) { name, context, data in
                        onAction(surface, name, context, data)
                    }
                    .id(surface.id)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(DS.Spacing.xxl)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxHeight: DS.Control.interactionPanelMaxHeight)
        .fixedSize(horizontal: false, vertical: true)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: DS.Radius.panel, style: .continuous))
    }
}
