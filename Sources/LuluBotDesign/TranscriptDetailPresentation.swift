import SwiftUI

public extension View {
    /// 对话里「点开看详情」的统一入口（过程步骤、已提交卡片）：内容两端共用，呈现方式按平台习惯分开——
    /// Mac 用系统 popover 指向触发控件、限定在聊天消息区里展开（固定宽度、超高滚动），iOS 用可拖动高度的 sheet。
    /// 详情不在对话里原地展开，行高不随交互变化。
    /// - Parameters:
    ///   - width: Mac popover 的内容宽度（iOS sheet 撑满屏宽）
    ///   - maxHeight: Mac popover 的最大高度，超出滚动（消息区放不下时再压低）（iOS sheet 由用户拖动高度）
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
        containedPopover(isPresented: isPresented, maxHeight: maxHeight) { availableHeight in
            let sized = content()
                .padding(DS.Spacing.xxl)
                .frame(width: width, alignment: .leading)
            ViewThatFits(in: .vertical) {
                sized
                ScrollView { sized }
            }
            .frame(maxHeight: availableHeight)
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
