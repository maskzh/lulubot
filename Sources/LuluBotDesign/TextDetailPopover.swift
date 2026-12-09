import LuluBotCore
import SwiftUI

/// 原文浮层内部常量
private enum TextDetailPopoverConstants {
    /// 拷贝成功打勾反馈的保持时长
    static let copiedFeedbackDuration: Duration = .seconds(1.5)
}

/// 共享的「头部 + 复制按钮 + 滚动原文」浮层容器（Mac 与 iOS 共用）
public struct TextDetailPopover<Header: View>: View {
    public let text: String
    public let copyHelp: String
    private let header: Header

    @State private var copied = false
    @State private var resetTask: Task<Void, Never>?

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
                Button {
                    copyToPasteboard(text)
                    copied = true
                    resetTask?.cancel()
                    resetTask = Task {
                        try? await Task.sleep(for: TextDetailPopoverConstants.copiedFeedbackDuration)
                        guard !Task.isCancelled else { return }
                        copied = false
                    }
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.subheadline)
                        .foregroundStyle(copied ? BrandTheme.accent : .secondary)
                        .frame(width: DS.Control.smallIconButtonSize, height: DS.Control.smallIconButtonSize)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .hoverIconButton()
                .focusable(false)
                .help(copied ? L("已拷贝", "Copied") : copyHelp)
                .accessibilityLabel(copyHelp)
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
        .padding(.horizontal, DS.Spacing.xxl)
        .padding(.vertical, DS.Layout.popoverVerticalPadding)
        .frame(idealWidth: DS.Layout.popoverWidth, maxWidth: DS.Layout.popoverWidth)
        .fixedSize(horizontal: false, vertical: true)
        .onDisappear {
            resetTask?.cancel()
            resetTask = nil
        }
    }
}
