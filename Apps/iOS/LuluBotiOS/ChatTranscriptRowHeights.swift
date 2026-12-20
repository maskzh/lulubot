import SwiftUI
import UIKit

/// 对话列表的行高缓存（与 Mac `TranscriptTableController` 同一思路）：显示前按宽度精确算出每行高度，
/// 列表不再「先估计、显示后实测」，首次贴底与翻看历史都不会因行高修正而跳动。
@MainActor
final class ChatTranscriptRowHeights<Item: Hashable> {
    /// 一行的测量方式
    enum Measurement {
        /// 已知高度（原生 Markdown 正文按宽度直接算出）
        case height(CGFloat)
        /// SwiftUI 托管行：离屏测量内容高度，再加上顶部留白
        case hosted(AnyView, topMargin: CGFloat)
    }

    private var heights: [Item: CGFloat] = [:]
    private var width: CGFloat = 0
    private lazy var sizingHost: UIHostingController<AnyView> = {
        let host = UIHostingController(rootView: AnyView(EmptyView()))
        host.sizingOptions = []
        return host
    }()

    /// 取某行高度（没有缓存时测量）；宽度变化时整表重测
    func height(for item: Item, width: CGFloat, contentWidth: CGFloat, measure: (Item) -> Measurement?) -> CGFloat {
        if abs(width - self.width) > 0.5 {
            heights.removeAll()
            self.width = width
        }
        if let cached = heights[item] { return cached }
        let height: CGFloat = switch measure(item) {
        case .height(let value):
            value
        case .hosted(let content, let topMargin):
            topMargin + measureHosted(content, width: contentWidth)
        case nil:
            1
        }
        let result = max(1, ceil(height))
        heights[item] = result
        return result
    }

    /// 实际渲染高度与缓存不一致时更新，返回是否有变化（缓存尚未建立时也直接采用实测高度）
    func update(_ item: Item, height: CGFloat) -> Bool {
        let value = max(1, ceil(height))
        if let cached = heights[item], abs(cached - value) <= 0.5 { return false }
        heights[item] = value
        return true
    }

    func invalidate<S: Sequence>(_ items: S) where S.Element == Item {
        for item in items { heights[item] = nil }
    }

    func invalidateAll() {
        heights.removeAll()
    }

    private func measureHosted(_ content: AnyView, width: CGFloat) -> CGFloat {
        sizingHost.rootView = AnyView(content.frame(width: width))
        return sizingHost.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height
    }
}
