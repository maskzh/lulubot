import LuluBotClient
import LuluBotCore
import SwiftUI

/// 身份标签（总管 / 负责人 / 成员共用）：Lead 身份保留品牌浅底，普通成员用中性浅底
public struct RoleBadge: View {
    /// 身份档位：决定文字与底色
    public enum Kind: Equatable, Sendable {
        /// 负责人 / 总管
        case lead
        /// 普通成员
        case member
    }

    let title: String
    let kind: Kind

    public init(title: String, kind: Kind) {
        self.title = title
        self.kind = kind
    }

    /// 项目成员身份展示文案（负责人 / 成员）
    public static func projectTitle(for role: ProjectMemberKind) -> String {
        switch role {
        case .lead: return L("负责人", "Lead")
        case .projectRole, .invited: return L("成员", "Member")
        }
    }

    public var body: some View {
        Text(title)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(foregroundStyle)
            .lineLimit(1)
            .padding(.horizontal, DS.Spacing.sm)
            .padding(.vertical, DS.Spacing.xxs)
            .background(backgroundStyle, in: Capsule())
            .fixedSize()
    }

    private var foregroundStyle: AnyShapeStyle {
        kind == .lead ? AnyShapeStyle(BrandTheme.accent) : AnyShapeStyle(.secondary)
    }

    private var backgroundStyle: AnyShapeStyle {
        kind == .lead ? BrandTheme.subtleTintFill : DS.Surface.infoBadgeFill
    }
}
