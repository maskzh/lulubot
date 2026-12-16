import SwiftUI

/// 应用内通知横幅（通用）：左侧可选图标/头像，右侧可选标题加最多两行正文，左对齐，样式参照系统通知
public struct NoticeBanner<Leading: View>: View {
    private let title: String?
    private let message: String
    private let leading: Leading

    /// 正文最多显示的行数，超出以省略号截断
    private static var messageLineLimit: Int { 2 }
    /// 有标题时正文前景不透明度（高于系统 .secondary，确保在玻璃表面上清晰易读）
    private static var subtitleOpacity: Double { 0.80 }

    public init(title: String? = nil, message: String, @ViewBuilder leading: () -> Leading) {
        self.title = title
        self.message = message
        self.leading = leading()
    }

    public var body: some View {
        HStack(spacing: DS.Spacing.lg) {
            leading
            VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                if let title, !title.isEmpty {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(title == nil ? Color.primary : Color.primary.opacity(Self.subtitleOpacity))
                    .lineLimit(Self.messageLineLimit)
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, DS.Spacing.xl)
        .padding(.vertical, DS.Spacing.lg)
        .floatingNoticeGlass(in: RoundedRectangle(cornerRadius: DS.Radius.panel, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

public extension NoticeBanner where Leading == EmptyView {
    init(title: String? = nil, message: String) {
        self.init(title: title, message: message) { EmptyView() }
    }
}
