import LuluBotCore
import SwiftUI

/// 统一的 28pt 圆形彩色图标徽标（`+` 与 `@` 浮层共用）
public struct ComposerPopoverBadge: View {
    let symbol: String
    let color: Color

    public init(symbol: String, color: Color) {
        self.symbol = symbol
        self.color = color
    }

    public var body: some View {
        Image(systemName: symbol)
            .font(.callout.weight(.semibold))
            .foregroundStyle(.white)
            .frame(width: DS.Popover.iconSize, height: DS.Popover.iconSize)
            .background(color.gradient, in: Circle())
    }
}

/// `@` 能力、技能与 Bot 菜单：与 `+` 菜单完全统一的 Liquid Glass 浮层设计，宽松双行排版 + 圆形彩色徽标 / Bot 头像
public struct MentionMenuView: View {
    /// 菜单状态模型（候选、分组、选中项与滚动版本）
    let model: MentionMenuModel
    /// 外部约束的最大高度（用于 iOS 顶层浮层按键盘与顶部安全区动态钳制，默认取设计令牌上限）
    let maxHeight: CGFloat

    public init(
        model: MentionMenuModel,
        maxHeight: CGFloat = DS.Layout.mentionMenuMaxHeight
    ) {
        self.model = model
        self.maxHeight = maxHeight
    }

    /// 设计系统允许的默认最大高度
    private nonisolated static let defaultMaxHeight = DS.Layout.mentionMenuMaxHeight
    /// 设计系统允许的最大宽度
    private static let maxWidth = DS.Layout.mentionMenuWidth
    /// 首帧估算时的单行高度基线
    private nonisolated static let estimatedRowHeight: CGFloat = 46
    /// 首帧估算时的分组标题高度基线
    private nonisolated static let estimatedSectionHeight: CGFloat = 26
    /// 首帧估算时的容器上下余量
    private nonisolated static let estimatedVerticalPadding: CGFloat = 20
    /// 首帧估算的最小高度下限
    private nonisolated static let minEstimatedHeight: CGFloat = 60
    /// 无匹配结果空态行高度
    nonisolated static let emptyStateHeight: CGFloat = 52
    /// 列表顶部滚动锚点标识（过滤结果变化时回到顶部）
    private static let topAnchorID = "mention-menu-top"

    /// 实际生效的高度上限（同时不超过外部可用高度与设计令牌上限）
    private var effectiveMaxHeight: CGFloat {
        max(0, min(Self.defaultMaxHeight, maxHeight))
    }

    /// 首帧估算高度（供外部宿主容器在 SwiftUI 首轮测量完成前预置初始高度，避免闪跳）
    public nonisolated static func estimatedHeight(for items: [MentionItem], maxHeight: CGFloat = DS.Layout.mentionMenuMaxHeight) -> CGFloat {
        let cap = max(0, min(defaultMaxHeight, maxHeight))
        guard cap > 0 else { return 0 }
        if items.isEmpty {
            return min(emptyStateHeight, cap)
        }
        let sections = Set(items.map(\.category)).count
        let estimate = CGFloat(items.count) * estimatedRowHeight
            + CGFloat(sections) * estimatedSectionHeight
            + estimatedVerticalPadding
        return min(max(estimate, minEstimatedHeight), cap)
    }

    public var body: some View {
        let cap = effectiveMaxHeight
        Group {
            if model.items.isEmpty {
                emptyState(cap: cap)
            } else {
                menuList(cap: cap)
            }
        }
        .frame(maxWidth: Self.maxWidth)
        // 滚动条与内容不越过圆角
        .clipShape(.rect(cornerRadius: DS.Popover.cornerRadius))
        .glassEffect(.regular, in: .rect(cornerRadius: DS.Popover.cornerRadius))
    }

    /// 无匹配结果空态
    private func emptyState(cap: CGFloat) -> some View {
        HStack(spacing: DS.Spacing.md) {
            Image(systemName: "magnifyingglass")
                .font(.callout)
                .foregroundStyle(.tertiary)
            Text(L("没有匹配的能力", "No matching capabilities"))
                .font(.callout)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, DS.Popover.containerPadding + DS.Popover.rowHorizontalPadding)
        .frame(height: min(Self.emptyStateHeight, cap > 0 ? cap : Self.emptyStateHeight))
    }

    /// 按显式分组两层稳定遍历渲染；真实内容高度由布局立即钳制，不使用懒加载或残留高度状态
    private func menuList(cap: CGFloat) -> some View {
        ScrollViewReader { proxy in
            MentionMenuScrollLayout(maxHeight: cap) {
                ScrollView {
                    VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                        Color.clear
                            .frame(height: 0)
                            .id(Self.topAnchorID)
                        ForEach(model.sections) { section in
                            if !section.isFirst {
                                Divider()
                                    .padding(.horizontal, DS.Spacing.lg)
                                    .padding(.vertical, DS.Spacing.xs)
                            }
                            Text(section.category.title)
                                .font(DS.Typography.sectionHeader)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, DS.Spacing.lg)
                                .padding(.top, section.isFirst ? DS.Spacing.xs : DS.Spacing.xxs)
                                .padding(.bottom, DS.Spacing.xs)
                            ForEach(section.rows) { row in
                                rowButton(row)
                            }
                        }
                    }
                    .padding(DS.Popover.containerPadding)
                }
                // 内容不超宽，禁止横向弹性回弹（触控板横扫时内容不左右晃）
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            }
            .onChange(of: model.contentRevision) { _, _ in
                proxy.scrollTo(Self.topAnchorID, anchor: .top)
            }
            .onChange(of: model.scrollRevision) { _, _ in
                guard let selectedID = model.selectedItem?.id else { return }
                proxy.scrollTo(selectedID)
            }
        }
    }

    private func rowButton(_ row: MentionMenuRowModel) -> some View {
        Button {
            model.select(row.item)
        } label: {
            MentionMenuRow(
                item: row.item,
                matchedBot: model.botsByItemId[row.item.id],
                isSelected: row.index == model.selectedIndex
            )
            .equatable()
        }
        .buttonStyle(.plain)
        // 禁用项不能点选、不随悬停高亮
        .disabled(row.item.isDisabled)
        .id(row.item.id)
        .onHover { hovering in
            if hovering { model.hover(row.index) }
        }
    }
}

/// 列表滚动容器：按真实内容高度贴合，超出上限才滚动（无懒加载估高与残留测量状态）
private struct MentionMenuScrollLayout: Layout {
    /// 允许的最大可视高度
    let maxHeight: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? DS.Layout.mentionMenuWidth
        guard let scroll = subviews.first else { return .zero }
        // 以不限高度测量内容真实高度，再按上限钳制
        let content = scroll.sizeThatFits(ProposedViewSize(width: width, height: nil))
        return CGSize(width: width, height: min(content.height, maxHeight))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let scroll = subviews.first else { return }
        scroll.place(
            at: bounds.origin,
            proposal: ProposedViewSize(width: bounds.width, height: bounds.height)
        )
    }
}

/// `@` 菜单单行内容（遵守 `Equatable` 隔离高亮态变更，避免键盘/悬停切换时全表重绘）
private struct MentionMenuRow: View, Equatable {
    let item: MentionItem
    let matchedBot: Bot?
    let isSelected: Bool

    /// 禁用态徽标与头像不透明度
    private static let disabledBadgeOpacity: Double = 0.45

    var body: some View {
        let isDisabled = item.isDisabled
        HStack(spacing: DS.Popover.iconTextSpacing) {
            Group {
                if let matchedBot {
                    BotAvatar(bot: matchedBot, size: DS.Popover.iconSize)
                } else {
                    ComposerPopoverBadge(symbol: item.symbol, color: DS.SemanticColor.color(for: item))
                }
            }
            .opacity(isDisabled ? Self.disabledBadgeOpacity : 1)

            VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                Text(item.title)
                    .font(DS.Typography.listItemTitle)
                    .foregroundStyle(isDisabled ? .secondary : .primary)
                    .lineLimit(1)
                Text(isDisabled ? (item.disabledReason ?? item.subtitle) : item.subtitle)
                    .font(DS.Typography.listMeta)
                    .foregroundStyle(isDisabled ? .tertiary : .secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: DS.Spacing.md)

            if isDisabled {
                Image(systemName: "lock.fill")
                    .font(.subheadline)
                    .foregroundStyle(.tertiary)
            }
        }
        .popoverRowSurface(isSelected: !isDisabled && isSelected)
    }
}

/// 移动端 `@` 提及候选弹窗顶层覆盖布局计算（坐标系：顶层宿主视图，左上角为原点，向下为 +Y）：
/// - 紧贴底部输入栏顶缘向上展开，刻意不受 UINavigationBar 限制从而完整覆盖在顶部导航栏之上；
/// - 顶部严格避让状态栏 / 刘海 / 灵动岛安全区，避免顶到时间与电量区；
/// - 左右避让容器边界与横屏安全区，并与输入栏保持水平对齐。
public enum MentionOverlayLayout {
    /// 可展示弹窗的最小高度阈值（低于此值说明极端空间不足，避免渲染裁切残影）
    public static let minimumDisplayHeight: CGFloat = DS.Control.capsuleHeight
    /// 默认与底部输入栏顶缘之间的垂直间距
    public static let defaultDockGap: CGFloat = DS.Spacing.md
    /// 默认与顶部状态栏/刘海安全区之间的呼吸间距
    public static let defaultTopSafeGap: CGFloat = DS.Spacing.md
    /// 默认左右外边距（与输入栏水平内边距对齐）
    public static let defaultHorizontalInset: CGFloat = DS.Spacing.xxl

    /// 单次布局计算出的弹窗约束范围与锚点
    public struct Placement: Equatable, Sendable {
        /// 弹窗在宿主坐标系中的左缘 X
        public let originX: CGFloat
        /// 弹窗允许的最大宽度
        public let maxWidth: CGFloat
        /// 弹窗底缘 Y（紧贴输入栏顶缘上方）
        public let bottomY: CGFloat
        /// 弹窗顶缘不可逾越的红线 Y（顶部状态栏安全区 + 呼吸间距）
        public let topLimitY: CGFloat
        /// 弹窗允许的最大高度（已同时受设计上限与可用空间钳制）
        public let maxHeight: CGFloat

        /// 当前可用空间是否足以正常展示弹窗
        public var canDisplay: Bool {
            maxWidth > 0 && maxHeight >= MentionOverlayLayout.minimumDisplayHeight
        }

        /// 按实际测量内容尺寸计算紧贴底缘向上展开的最终 frame（收缩宿主视图热区，确保透明区完全透传）
        public func contentFrame(measuredSize: CGSize) -> CGRect {
            let resolvedWidth = measuredSize.width > 0 ? min(maxWidth, measuredSize.width) : maxWidth
            let resolvedHeight = min(maxHeight, max(0, measuredSize.height))
            return CGRect(
                x: originX,
                y: bottomY - resolvedHeight,
                width: max(0, resolvedWidth),
                height: resolvedHeight
            )
        }
    }

    /// 根据宿主容器、安全区与底部输入栏位置计算弹窗最大可用区域
    public static func placement(
        containerBounds: CGRect,
        safeAreaTop: CGFloat,
        safeAreaLeading: CGFloat = 0,
        safeAreaTrailing: CGFloat = 0,
        dockFrame: CGRect,
        horizontalInset: CGFloat = defaultHorizontalInset,
        dockGap: CGFloat = defaultDockGap,
        topSafeGap: CGFloat = defaultTopSafeGap,
        maxMenuWidth: CGFloat = DS.Layout.mentionMenuWidth,
        maxMenuHeight: CGFloat = DS.Layout.mentionMenuMaxHeight
    ) -> Placement {
        let clampedSafeTop = max(0, safeAreaTop)
        let clampedSafeLeading = max(0, safeAreaLeading)
        let clampedSafeTrailing = max(0, safeAreaTrailing)

        let minLeading = containerBounds.minX + clampedSafeLeading + horizontalInset
        let maxTrailing = containerBounds.maxX - clampedSafeTrailing - horizontalInset
        let dockLeading = dockFrame.width > 0 ? dockFrame.minX + horizontalInset : minLeading
        let dockTrailing = dockFrame.width > 0 ? dockFrame.maxX - horizontalInset : maxTrailing

        let leading = max(minLeading, dockLeading)
        let trailing = min(maxTrailing, dockTrailing)
        let availableWidth = max(0, trailing - leading)
        let width = min(maxMenuWidth, availableWidth)

        let topLimitY = containerBounds.minY + clampedSafeTop + topSafeGap
        let bottomY = dockFrame.minY - dockGap
        let availableHeight = max(0, bottomY - topLimitY)
        let height = min(maxMenuHeight, availableHeight)

        return Placement(
            originX: leading,
            maxWidth: width,
            bottomY: bottomY,
            topLimitY: topLimitY,
            maxHeight: height
        )
    }

    /// 统一判定顶层 `@` 候选弹窗是否应处于展示态
    public static func shouldPresent(
        hasTarget: Bool,
        isVisibleOnScreen: Bool,
        isPrewarming: Bool,
        isComposerFocused: Bool,
        hasActiveMentionQuery: Bool,
        isCoveredByBlockingPrompt: Bool
    ) -> Bool {
        hasTarget
            && isVisibleOnScreen
            && !isPrewarming
            && isComposerFocused
            && hasActiveMentionQuery
            && !isCoveredByBlockingPrompt
    }
}
