import SwiftUI

public extension View {
    /// 对话里「点开看详情」的统一入口（过程步骤、已提交卡片）：内容两端共用，呈现方式按平台习惯分开——
    /// Mac 经窗口级 `MacSheetPresenter` 按 `.detail` 档动态呈现居中 Sheet（超高在 Sheet 内滚动），iOS 用可拖动高度的 sheet。
    /// 详情不在对话里原地展开，行高不随交互变化。
    func transcriptDetail<Content: View>(
        isPresented: Binding<Bool>,
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        #if os(iOS)
        sheet(isPresented: isPresented) {
            ScrollView {
                content()
                    .padding(DS.Spacing.xxl)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .detailSheetPresentation()
        }
        #else
        macWindowSheet(isPresented: isPresented, sizing: .detail) { context in
            TranscriptDetailSheet(width: context.width, onClose: context.close) {
                content()
            }
        }
        #endif
    }
}

#if os(iOS)
extension View {
    /// iOS 详情 sheet 的统一外观：可拖到半屏 / 全屏，显示拖动条
    func detailSheetPresentation() -> some View {
        presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
    }
}
#endif

#if os(macOS)
/// Mac 对话内详情 Sheet 内容：顶部关闭按钮 + 短内容紧凑高度 / 长内容在最大高度内滚动
private struct TranscriptDetailSheet<Content: View>: View {
    let width: CGFloat
    let onClose: () -> Void
    let content: Content

    init(width: CGFloat, onClose: @escaping () -> Void, @ViewBuilder content: () -> Content) {
        self.width = width
        self.onClose = onClose
        self.content = content()
    }

    private var sizedContent: some View {
        content
            .padding(DS.Spacing.xxl)
            .frame(width: width, alignment: .leading)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Spacer(minLength: 0)
                MacSheetCloseButton(action: onClose)
            }
            .padding(.horizontal, DS.Spacing.xxl)
            .padding(.top, DS.Spacing.xl)
            .padding(.bottom, DS.Spacing.xs)

            ViewThatFits(in: .vertical) {
                sizedContent
                ScrollView { sizedContent }
            }
        }
        .frame(width: width)
    }
}
#endif
