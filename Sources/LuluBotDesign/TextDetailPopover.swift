import LuluBotCore
import SwiftUI

/// 共享的「头部 + 拷贝按钮 + 滚动原文」浮层容器（Mac 与 iOS 共用）
public struct TextDetailPopover<Header: View>: View {
    public let text: String
    public let copyHelp: String
    private let header: Header

    public init(
        text: String,
        copyHelp: String = L("拷贝原文", "Copy Text"),
        @ViewBuilder header: () -> Header
    ) {
        self.text = text
        self.copyHelp = copyHelp
        self.header = header()
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.xl) {
            HStack(spacing: DS.Spacing.sm) {
                header
                Spacer(minLength: DS.Spacing.sm)
                CopyIconButton(
                    text: text,
                    size: DS.Control.smallIconButtonSize,
                    copyHelp: copyHelp
                )
            }

            ScrollView {
                Text(text)
                    .font(.body)
                    .lineSpacing(DS.Typography.lineSpacing)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: DS.Layout.popoverMaxHeight)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(DS.Spacing.xxl)
        .frame(idealWidth: DS.Layout.popoverWidth, maxWidth: DS.Layout.popoverWidth)
        .fixedSize(horizontal: false, vertical: true)
    }
}
