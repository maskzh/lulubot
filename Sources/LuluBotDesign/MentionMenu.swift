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
    let items: [MentionItem]
    let bots: [Bot]
    let selectedIndex: Int?
    /// 键盘移动选中项时递增，触发滚动到选中项
    let scrollRevision: Int
    let onHover: (Int) -> Void
    let onSelect: (MentionItem) -> Void

    @State private var measuredContentHeight: CGFloat = 0

    public init(items: [MentionItem], bots: [Bot], selectedIndex: Int?, scrollRevision: Int, onHover: @escaping (Int) -> Void, onSelect: @escaping (MentionItem) -> Void) {
        self.items = items
        self.bots = bots
        self.selectedIndex = selectedIndex
        self.scrollRevision = scrollRevision
        self.onHover = onHover
        self.onSelect = onSelect
    }

    private static let maxHeight = DS.Layout.mentionMenuMaxHeight
    private static let maxWidth = DS.Layout.mentionMenuWidth

    private var resolvedScrollHeight: CGFloat {
        if measuredContentHeight > 0 {
            return min(measuredContentHeight, Self.maxHeight)
        }
        // 首帧兜底高度估算，避免浮层展开时高度跳变
        let sections = Set(items.map(\.category)).count
        let estimate = CGFloat(items.count) * 46 + CGFloat(sections) * 26 + 20
        return min(max(estimate, 60), Self.maxHeight)
    }

    public var body: some View {
        Group {
            if items.isEmpty {
                HStack(spacing: DS.Spacing.md) {
                    Image(systemName: "magnifyingglass")
                        .font(.callout)
                        .foregroundStyle(.tertiary)
                    Text(L("没有匹配的能力", "No matching capabilities"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 14)
                .frame(height: 52)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                                if index == 0 || items[index - 1].category != item.category {
                                    if index > 0 {
                                        Divider()
                                            .padding(.horizontal, DS.Spacing.lg)
                                            .padding(.vertical, DS.Spacing.xs)
                                    }
                                    Text(item.category.title)
                                        .font(DS.Typography.sectionHeader)
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, DS.Spacing.lg)
                                        .padding(.top, index == 0 ? DS.Spacing.xs : DS.Spacing.xxs)
                                        .padding(.bottom, DS.Spacing.xs)
                                }
                                Button { onSelect(item) } label: {
                                    row(item, selected: index == selectedIndex)
                                }
                                .buttonStyle(.plain)
                                // 不可用项不能点选、不随悬停高亮
                                .disabled(!item.isAvailable)
                                .id(index)
                                .onHover { if $0, item.isAvailable { onHover(index) } }
                            }
                        }
                        .padding(DS.Popover.containerPadding)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { measuredContentHeight = $0 }
                    }
                    .frame(height: resolvedScrollHeight)
                    // 内容不超宽，禁止横向弹性回弹（触控板横扫时内容不左右晃）
                    .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                    .onChange(of: scrollRevision) { _, _ in
                        if let selectedIndex { proxy.scrollTo(selectedIndex) }
                    }
                }
            }
        }
        .frame(maxWidth: Self.maxWidth)
        .glassEffect(.regular, in: .rect(cornerRadius: DS.Popover.cornerRadius))
    }

    private func row(_ item: MentionItem, selected: Bool) -> some View {
        HStack(spacing: DS.Popover.iconTextSpacing) {
            badge(for: item)
                .opacity(item.isAvailable ? 1 : 0.5)

            VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                Text(item.title)
                    .font(.body.weight(.medium))
                    .foregroundStyle(item.isAvailable ? .primary : .secondary)
                    .lineLimit(1)
                Text(item.isAvailable ? item.subtitle : (item.unavailableReason ?? item.subtitle))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: DS.Spacing.md)

            if !item.isAvailable {
                Image(systemName: "lock.fill")
                    .font(.subheadline)
                    .foregroundStyle(.tertiary)
            }
        }
        .popoverRowSurface(isSelected: selected)
    }

    @ViewBuilder
    private func badge(for item: MentionItem) -> some View {
        if item.category == .bot, let matched = bots.first(where: { "bot:\($0.id)" == item.id || $0.name == item.title }) {
            BotAvatar(bot: matched, size: DS.Popover.iconSize)
        } else {
            ComposerPopoverBadge(symbol: item.symbol, color: DS.SemanticColor.color(for: item))
        }
    }
}
