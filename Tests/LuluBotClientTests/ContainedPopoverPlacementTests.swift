#if os(macOS)
import CoreGraphics
import SwiftUI
import Testing
@testable import LuluBotDesign

@Suite("对话详情 popover 限定在消息区里展开")
struct ContainedPopoverPlacementTests {
    /// 消息区：窗口坐标（左下为原点），x 200…900、y 100…700
    private let area = CGRect(x: 200, y: 100, width: 700, height: 600)
    private let maxHeight: CGFloat = 320

    private func place(_ anchor: CGRect, in area: CGRect? = nil) -> ContainedPopoverPlacement {
        ContainedPopoverPlacement.compute(anchorFrame: anchor, area: area ?? self.area, maxHeight: maxHeight)
    }

    @Test("下方放得下就往下展开，用满最大高度")
    func opensBelowWhenRoomy() {
        let placement = place(CGRect(x: 400, y: 600, width: 120, height: 24))
        #expect(placement.arrowEdge == .bottom)
        #expect(placement.maxHeight == maxHeight)
    }

    @Test("下方不够、上方够就往上展开")
    func opensAboveWhenBelowIsShort() {
        let placement = place(CGRect(x: 400, y: 150, width: 120, height: 24))
        #expect(placement.arrowEdge == .top)
        #expect(placement.maxHeight == maxHeight)
    }

    @Test("上下都不够时选空间大的一边，并把高度压到放得下")
    func shrinksToLargerSide() {
        let small = CGRect(x: 200, y: 100, width: 700, height: 400)
        let anchor = CGRect(x: 400, y: 260, width: 120, height: 24)
        let placement = place(anchor, in: small)
        #expect(placement.arrowEdge == .top)
        let above = small.maxY - ContainedPopoverPlacement.areaMargin - anchor.maxY - ContainedPopoverPlacement.chromeHeight
        #expect(placement.maxHeight == above)
    }

    @Test("锚点是整个触发元素，箭头对准元素水平中心")
    func anchorsWholeElementWidth() {
        let anchor = CGRect(x: 216, y: 600, width: 160, height: 24)
        let placement = place(anchor)
        #expect(placement.anchor == CGRect(x: 0, y: 0, width: 160, height: 24))
    }

    @Test("比消息区还高的长卡片只按露出的部分算锚点")
    func clipsTallAnchorToVisiblePart() {
        let anchor = CGRect(x: 300, y: 300, width: 400, height: 1000)
        let placement = place(anchor)
        let top = anchor.maxY - placement.anchor.minY
        #expect(top <= area.maxY - ContainedPopoverPlacement.areaMargin)
        #expect(anchor.maxY - placement.anchor.maxY >= anchor.minY)
        #expect(placement.maxHeight >= ContainedPopoverPlacement.minContentHeight)
    }

    @Test("popover 窗口伸进侧栏时右移贴住消息区左边")
    func clampsIntoAreaFromLeft() {
        let frame = CGRect(x: 100, y: 300, width: 386, height: 200)
        #expect(ContainedPopoverPlacement.clampedOriginX(popoverFrame: frame, area: area) == area.minX)
    }

    @Test("popover 窗口伸出右边时左移贴住消息区右边")
    func clampsIntoAreaFromRight() {
        let frame = CGRect(x: 700, y: 300, width: 386, height: 200)
        #expect(ContainedPopoverPlacement.clampedOriginX(popoverFrame: frame, area: area) == area.maxX - 386)
    }

    @Test("已在消息区里时不挪；消息区比 popover 窄时居中")
    func keepsOrCenters() {
        let inside = CGRect(x: 400, y: 300, width: 386, height: 200)
        #expect(ContainedPopoverPlacement.clampedOriginX(popoverFrame: inside, area: area) == 400)
        let narrow = CGRect(x: 200, y: 100, width: 300, height: 600)
        #expect(ContainedPopoverPlacement.clampedOriginX(popoverFrame: inside, area: narrow) == narrow.midX - 193)
    }
}
#endif
