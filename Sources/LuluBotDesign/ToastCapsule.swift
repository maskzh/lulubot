import SwiftUI

/// 轻提示胶囊（Mac 与 iOS 共用样式）：iOS 浮在页面顶部，Mac 浮在输入框上方
public struct ToastCapsule: View {
    private let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var body: some View {
        Text(message)
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.primary)
            .multilineTextAlignment(.center)
            .padding(.horizontal, DS.Spacing.xxl)
            .padding(.vertical, DS.Spacing.md)
            .glassEffect(.regular, in: .capsule)
    }
}
