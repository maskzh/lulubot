import Foundation
import Testing
@testable import LuluBotDesign

@Suite("内联标签原文浮层对齐与屏幕钳制")
struct InlineTokenDetailLayoutTests {
    @Test("右对齐模式浮层右缘与用户消息气泡右缘对齐，空间不足时自动上翻且不越界")
    func trailingAlignmentAndEdgeFlip() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let panelSize = CGSize(width: 360, height: 140)

        // 正常居中高度：浮层右缘与气泡右缘齐平，位于气泡正下方
        let bubble = CGRect(x: 900, y: 500, width: 180, height: 40)
        let below = InlineTokenDetailPopoverLayout.panelFrame(
            anchorRect: bubble,
            panelSize: panelSize,
            visibleScreen: screen,
            alignment: .trailing,
            preferredEdge: .below,
            gap: 6,
            edgeMargin: 8
        )
        #expect(below.maxX == bubble.maxX)
        #expect(below.maxY == bubble.minY - 6)

        // 气泡贴近屏幕底边：自动翻到气泡正上方，仍保持右对齐
        let nearBottom = CGRect(x: 900, y: 60, width: 180, height: 40)
        let flipped = InlineTokenDetailPopoverLayout.panelFrame(
            anchorRect: nearBottom,
            panelSize: panelSize,
            visibleScreen: screen,
            alignment: .trailing,
            preferredEdge: .below,
            gap: 6,
            edgeMargin: 8
        )
        #expect(flipped.maxX == nearBottom.maxX)
        #expect(flipped.minY == nearBottom.maxY + 6)

        // 左对齐输入框胶囊：优先放在上方，且不超出屏幕左边界
        let composerPill = CGRect(x: 4, y: 80, width: 100, height: 22)
        let above = InlineTokenDetailPopoverLayout.panelFrame(
            anchorRect: composerPill,
            panelSize: panelSize,
            visibleScreen: screen,
            alignment: .leading,
            preferredEdge: .above,
            gap: 6,
            edgeMargin: 8
        )
        #expect(above.minX == 8)
        #expect(above.minY == composerPill.maxY + 6)
    }
}
