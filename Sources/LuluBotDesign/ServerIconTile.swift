import LuluBotClient
import SwiftUI

/// 服务器图标选择格子（Mac 图标 popover 与 iOS 编辑面板共用）：
/// 选中 = 品牌色图标与文字 + 浅品牌底（不加描边）；未选中 = 中性图标与文字 + 中性浅底
public struct ServerIconTile: View {
    let icon: ServerIcon
    let isSelected: Bool

    public init(icon: ServerIcon, isSelected: Bool) {
        self.icon = icon
        self.isSelected = isSelected
    }

    public var body: some View {
        VStack(spacing: DS.Spacing.xs) {
            Image(systemName: icon.symbolName)
                .font(.system(size: DS.FontSize.xl, weight: .medium))
                .foregroundStyle(isSelected ? BrandTheme.accent : Color.primary)
                .frame(height: DS.Avatar.md)
            Text(icon.label)
                .font(.caption2.weight(isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? BrandTheme.accent : Color.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, DS.Spacing.sm)
        .background(
            RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous)
                .fill(backgroundStyle)
        )
        .contentShape(RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
    }

    private var backgroundStyle: AnyShapeStyle {
        isSelected ? BrandTheme.selectionTintFill : AnyShapeStyle(DS.Surface.avatarNeutralFill)
    }
}
