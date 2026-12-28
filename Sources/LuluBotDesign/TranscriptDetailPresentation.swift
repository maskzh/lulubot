import SwiftUI

public extension View {
    /// 对话里「点开看详情」的统一入口（过程步骤、已提交卡片）：内容两端共用，呈现方式按平台习惯分开——
    /// Mac 经窗口级 `MacSheetPresenter` 呈现居中 Sheet（固定宽度、超高在 Sheet 内滚动），iOS 用可拖动高度的 sheet。
    /// 详情不在对话里原地展开，行高不随交互变化。
    /// - Parameters:
    ///   - width: Mac Sheet 的内容宽度（受父窗口封顶；iOS sheet 撑满屏宽）
    ///   - maxHeight: Mac Sheet 的最大高度（受父窗口封顶；iOS sheet 由用户拖动高度）
    func transcriptDetail<Content: View>(
        isPresented: Binding<Bool>,
        width: CGFloat,
        maxHeight: CGFloat,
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
        macWindowSheet(isPresented: isPresented, width: width, maxHeight: maxHeight) { context in
            TranscriptDetailSheet(width: context.width, maxHeight: context.maxHeight, onClose: context.close) {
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
    let maxHeight: CGFloat
    let onClose: () -> Void
    let content: Content

    init(width: CGFloat, maxHeight: CGFloat, onClose: @escaping () -> Void, @ViewBuilder content: () -> Content) {
        self.width = width
        self.maxHeight = maxHeight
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
        .frame(maxHeight: maxHeight, alignment: .top)
    }
}
#endif
