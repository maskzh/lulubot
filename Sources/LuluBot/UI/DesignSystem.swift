import AppKit
import LuluBotCore
import LuluBotDesign
import SwiftUI

// 平台无关的设计令牌与修饰（BrandTheme、DS、悬停与卡片修饰、头像）在 LuluBotDesign，Mac 与 iOS 共用；这里只放 Mac 专属部分

// MARK: - 品牌主题（AppKit 取值）

extension BrandTheme {
    nonisolated static var nsAccent: NSColor { NSColor(srgbRed: 0.69, green: 0.42, blue: 0.19, alpha: 1) }
}

// MARK: - 窗口与浮层布局规范

/// 全应用统一的窗口尺寸与浮层边距规范（主窗口、Bot 独立窗口、设置窗口共用，杜绝边距不一致）
enum WindowLayout {
    /// 顶部浮动栏（会话标题 / 设置分页 / 右上角按钮）与底部输入框共用的垂直外边距
    static let edgeVerticalInset: CGFloat = 14
    /// 顶部右侧按钮与底部输入框共用的水平外边距
    static let edgeHorizontalInset: CGFloat = 16
    /// 顶部玻璃胶囊与底部输入框单行高度（严格等高）
    static let controlHeight: CGFloat = DS.Control.capsuleHeight
    /// 顶部柔和渐隐遮罩高度（edgeVerticalInset + controlHeight + 渐隐余量）
    static let topFadeHeight: CGFloat = edgeVerticalInset + controlHeight + 18
    /// 浮动菜单相对触发按钮的间距（+ 菜单、@ 菜单、⌘K 更多菜单统一）
    static let popoverSpacing: CGFloat = DS.Popover.anchorSpacing
    /// 顶部「更多」菜单距顶边偏移（edgeVerticalInset + controlHeight + popoverSpacing）
    static let topMenuOffset: CGFloat = edgeVerticalInset + controlHeight + popoverSpacing
    /// 对话阅读区与输入框统一的最大宽度
    static let maxContentWidth: CGFloat = 720
    /// macOS List 自带的行左右边距（listRowInsets 清零后仍保留）
    static let listRowHorizontalInset: CGFloat = 8
    /// 聊天记录内容区水平内边距：加上 List 自带边距后与输入框外缘相同，消息左右边缘对齐输入框
    static let transcriptHorizontalPadding: CGFloat = edgeHorizontalInset - listRowHorizontalInset
    /// 左侧原生两栏侧栏默认宽度
    static let sidebarWidth: CGFloat = 260
    /// 左侧侧栏可拖拽最小宽度
    static let sidebarMinWidth: CGFloat = 220
    /// 左侧侧栏可拖拽最大宽度
    static let sidebarMaxWidth: CGFloat = 320
    /// 侧栏顶部与红绿灯同行的工具行高度（与右侧顶栏共用垂直节奏）
    static let sidebarHeaderHeight: CGFloat = edgeVerticalInset + controlHeight

    /// 主窗口默认与最小尺寸
    static let mainDefaultSize = NSSize(width: 920, height: 640)
    static let mainMinSize = NSSize(width: 720, height: 480)
    /// Bot 独立窗口默认与最小尺寸
    static let standaloneDefaultSize = NSSize(width: 620, height: 560)
    static let standaloneMinSize = NSSize(width: 440, height: 400)
    /// 设置窗口默认与最小尺寸
    static let settingsDefaultSize = NSSize(width: 580, height: 580)
    static let settingsMinSize = NSSize(width: 520, height: 480)
}

// MARK: - 共享原生视觉组件

/// 顶部柔和渐隐遮罩（设置窗口用；聊天窗口改用系统滚动边缘效果。保证滚动内容在顶部玻璃胶囊下方自然隐去）
struct TopEdgeFadeOverlay: View {
    var body: some View {
        LinearGradient(
            stops: [
                .init(color: DS.Surface.pageBackground.opacity(0.96), location: 0),
                .init(color: DS.Surface.pageBackground.opacity(0.75), location: 0.55),
                .init(color: DS.Surface.pageBackground.opacity(0), location: 1)
            ],
            startPoint: .top,
            endPoint: .bottom
        )
        .frame(height: WindowLayout.topFadeHeight)
        .ignoresSafeArea(edges: .top)
        .allowsHitTesting(false)
    }
}

/// 统一弹窗标题栏（快捷键一览等所有 Sheet 共用）
struct SheetHeader<Trailing: View>: View {
    let title: String
    let onClose: () -> Void
    @ViewBuilder let trailing: Trailing

    init(title: String, onClose: @escaping () -> Void, @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.onClose = onClose
        self.trailing = trailing()
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: DS.Spacing.lg) {
                Text(title)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                trailing
                Button(action: onClose) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .symbolRenderingMode(.hierarchical)
                }
                .buttonStyle(.plain)
                .hoverTextButton()
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel(L("关闭", "Close"))
                .help(L("关闭 (Esc)", "Close (Esc)"))
            }
            .padding(.horizontal, DS.Control.sheetHeaderHorizontalPadding)
            .padding(.vertical, DS.Control.sheetHeaderVerticalPadding)

            Divider()
        }
    }
}

extension SheetHeader where Trailing == EmptyView {
    init(title: String, onClose: @escaping () -> Void) {
        self.init(title: title, onClose: onClose) { EmptyView() }
    }
}
