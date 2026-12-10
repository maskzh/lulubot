import Foundation
import LuluBotCore
import Testing

@Suite("划词手势判定、自动收起与屏幕定位")
struct SelectionTriggerEvaluatorTests {
    @Test("普通单击与微小手抖不触发划词")
    func ignoresSingleClickAndTinyJitter() {
        var evaluator = SelectionTriggerEvaluator()
        evaluator.recordLeftMouseDown(at: CGPoint(x: 100, y: 100))
        evaluator.recordLeftMouseDragged(at: CGPoint(x: 102, y: 101))
        evaluator.recordLeftMouseDragged(at: CGPoint(x: 103, y: 101))
        evaluator.recordLeftMouseDragged(at: CGPoint(x: 104, y: 101))
        #expect(evaluator.evaluateLeftMouseUp(at: CGPoint(x: 104, y: 101), clickCount: 1) == false)

        // 单击不拖拽
        evaluator.recordLeftMouseDown(at: CGPoint(x: 200, y: 200))
        #expect(evaluator.evaluateLeftMouseUp(at: CGPoint(x: 200, y: 200), clickCount: 1) == false)
    }

    @Test("有效左键拖拽、双击、三击均触发划词，且 reset 后取消")
    func triggersOnValidDragAndMultiClick() {
        var evaluator = SelectionTriggerEvaluator()
        evaluator.recordLeftMouseDown(at: CGPoint(x: 100, y: 100))
        evaluator.recordLeftMouseDragged(at: CGPoint(x: 110, y: 100))
        evaluator.recordLeftMouseDragged(at: CGPoint(x: 120, y: 100))
        evaluator.recordLeftMouseDragged(at: CGPoint(x: 135, y: 100))
        #expect(evaluator.evaluateLeftMouseUp(at: CGPoint(x: 135, y: 100), clickCount: 1) == true)

        // 快速短拖拽（macOS 合并为 1–2 次 dragged 事件但位移超过阈值）也应触发
        evaluator.recordLeftMouseDown(at: CGPoint(x: 100, y: 100))
        evaluator.recordLeftMouseDragged(at: CGPoint(x: 120, y: 100))
        #expect(evaluator.evaluateLeftMouseUp(at: CGPoint(x: 125, y: 100), clickCount: 1) == true)

        // 双击选词
        evaluator.recordLeftMouseDown(at: CGPoint(x: 100, y: 100))
        #expect(evaluator.evaluateLeftMouseUp(at: CGPoint(x: 100, y: 100), clickCount: 2) == true)

        // 三击选段
        evaluator.recordLeftMouseDown(at: CGPoint(x: 100, y: 100))
        #expect(evaluator.evaluateLeftMouseUp(at: CGPoint(x: 100, y: 100), clickCount: 3) == true)

        // 中途被打断（reset）后抬起不再触发
        evaluator.recordLeftMouseDown(at: CGPoint(x: 100, y: 100))
        evaluator.recordLeftMouseDragged(at: CGPoint(x: 120, y: 100))
        evaluator.recordLeftMouseDragged(at: CGPoint(x: 140, y: 100))
        evaluator.recordLeftMouseDragged(at: CGPoint(x: 160, y: 100))
        evaluator.reset()
        #expect(evaluator.evaluateLeftMouseUp(at: CGPoint(x: 160, y: 100), clickCount: 1) == false)
    }

    @Test("滚轮累计位移与鼠标离开外扩区按阈值收起浮条")
    func visibilityDismissRules() {
        var visibility = SelectionPopupVisibility()
        #expect(visibility.shouldDismissOnScroll(deltaY: 30) == false)
        #expect(visibility.shouldDismissOnScroll(deltaY: 40) == false)
        #expect(visibility.shouldDismissOnScroll(deltaY: 20) == true)

        visibility.reset()
        #expect(visibility.shouldDismissOnScroll(deltaY: -50) == false)
        #expect(visibility.shouldDismissOnScroll(deltaY: -40) == true)

        let frame = CGRect(x: 200, y: 200, width: 180, height: 40)
        #expect(SelectionPopupVisibility.shouldDismissOnMouseMove(point: CGPoint(x: 250, y: 220), panelFrame: frame) == false)
        #expect(SelectionPopupVisibility.shouldDismissOnMouseMove(point: CGPoint(x: 100, y: 220), panelFrame: frame) == false)
        #expect(SelectionPopupVisibility.shouldDismissOnMouseMove(point: CGPoint(x: 50, y: 220), panelFrame: frame) == true)
    }

    @Test("浮条定位优先光标上方，靠近屏幕顶边自动翻到下方且不越界")
    func panelFrameClampsToVisibleScreen() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let size = CGSize(width: 200, height: 40)

        // 屏幕中央：放在光标上方
        let mid = SelectionPopupLayout.panelFrame(anchor: CGPoint(x: 700, y: 400), panelSize: size, visibleScreen: screen)
        #expect(mid.minY == 414)
        #expect(mid.minX == 600)

        // 贴近顶边：翻转到光标下方
        let nearTop = SelectionPopupLayout.panelFrame(anchor: CGPoint(x: 700, y: 880), panelSize: size, visibleScreen: screen)
        #expect(nearTop.maxY <= 880 - SelectionPopupLayout.verticalGap + 1)
        #expect(nearTop.maxY <= screen.maxY - SelectionPopupLayout.screenEdgeMargin)

        // 贴近左边缘：钳制到安全边距
        let nearLeft = SelectionPopupLayout.panelFrame(anchor: CGPoint(x: 10, y: 400), panelSize: size, visibleScreen: screen)
        #expect(nearLeft.minX == SelectionPopupLayout.screenEdgeMargin)
    }

    @Test("点「更多」展开后左边缘不动，右侧放不下时左移且不越界")
    func expandedFrameKeepsLeftEdge() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let current = CGRect(x: 600, y: 400, width: 240, height: 48)
        let size = CGSize(width: 400, height: 48)

        let mid = SelectionPopupLayout.expandedFrame(current: current, panelSize: size, visibleScreen: screen)
        #expect(mid == CGRect(x: 600, y: 400, width: 400, height: 48))

        let nearRight = CGRect(x: 1180, y: 400, width: 240, height: 48)
        let shifted = SelectionPopupLayout.expandedFrame(current: nearRight, panelSize: size, visibleScreen: screen)
        #expect(shifted.maxX == screen.maxX - SelectionPopupLayout.screenEdgeMargin)
        #expect(shifted.minY == 400)
    }

    @Test("过滤访达、投屏与截图浮层进程，放行常见阅读与终端应用")
    func filtersIgnoredBundleIdentifiers() {
        #expect(SelectionCapturePolicy.shouldIgnoreBundle("com.apple.finder") == true)
        #expect(SelectionCapturePolicy.shouldIgnoreBundle("com.apple.ScreenContinuity") == true)
        #expect(SelectionCapturePolicy.shouldIgnoreBundle("com.electron.lark.helper") == true)
        #expect(SelectionCapturePolicy.shouldIgnoreBundle("com.apple.Safari") == false)
        #expect(SelectionCapturePolicy.shouldIgnoreBundle("com.electron.lark") == false)
        #expect(SelectionCapturePolicy.shouldIgnoreBundle(nil) == false)
    }

    @Test("悬停名称气泡优先位于主浮条上方并居中对齐目标，靠近顶边或边缘时自动翻转与钳制")
    func tooltipFrameAlignsAndClamps() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let tipSize = CGSize(width: 100, height: 30)

        // 常规位置：放在主浮条正上方并按 anchorCenterX 居中
        let panelMid = CGRect(x: 600, y: 400, width: 160, height: 40)
        let above = SelectionPopupLayout.tooltipFrame(
            anchorCenterX: 650,
            panelFrame: panelMid,
            tooltipSize: tipSize,
            visibleScreen: screen,
            overlap: 4
        )
        #expect(above.minX == 600)
        #expect(above.minY == 436)

        // 贴近顶边：翻转到主浮条下方
        let panelTop = CGRect(x: 600, y: 850, width: 160, height: 40)
        let below = SelectionPopupLayout.tooltipFrame(
            anchorCenterX: 650,
            panelFrame: panelTop,
            tooltipSize: tipSize,
            visibleScreen: screen,
            overlap: 4
        )
        #expect(below.maxY == 854)

        // 贴近左边缘：水平钳制到安全边距
        let panelLeft = CGRect(x: 8, y: 400, width: 80, height: 40)
        let clampedLeft = SelectionPopupLayout.tooltipFrame(
            anchorCenterX: 20,
            panelFrame: panelLeft,
            tooltipSize: tipSize,
            visibleScreen: screen
        )
        #expect(clampedLeft.minX == SelectionPopupLayout.screenEdgeMargin)
    }

    @Test("仅选区与引用标签返回可预览原文，工具/技能/文件标签不弹文本浮层")
    func previewableDetailTextOnlyForSelectionAndQuote() {
        let selection = InlineToken(kind: .selection, title: "Safari 选中", symbol: "text.quote", detail: "  选中正文  ")
        let quote = InlineToken(kind: .quote, title: "引用摘要", symbol: "text.quote", detail: "被引用回复")
        let emptySelection = InlineToken(kind: .selection, title: "空选区", symbol: "text.quote", detail: "   ")
        let tool = InlineToken(kind: .calendar, title: "日历", symbol: "calendar", detail: "查询日程")
        let file = InlineToken(kind: .file, title: "README.md", symbol: "doc", detail: "/tmp/README.md", openPathOrURL: "/tmp/README.md")

        #expect(selection.previewableDetailText == "选中正文")
        #expect(quote.previewableDetailText == "被引用回复")
        #expect(emptySelection.previewableDetailText == nil)
        #expect(tool.previewableDetailText == nil)
        #expect(file.previewableDetailText == nil)
    }
}
