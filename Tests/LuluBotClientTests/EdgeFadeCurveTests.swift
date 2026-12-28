#if os(macOS)
import Foundation
import Testing
@testable import LuluBot

@Suite("滚动边缘渐隐曲线")
struct EdgeFadeCurveTests {
    /// 顶部常驻高度：14 + 36 + 24
    private let standardHeight: CGFloat = WindowLayout.topFadeHeight
    /// 断言停靠点合法：位置严格递增、不透明度单调不增、范围在 0...1
    private func expectValid(_ stops: [(location: CGFloat, alpha: CGFloat)]) {
        #expect(!stops.isEmpty)
        #expect(stops.first?.location == 0)
        #expect(stops.last?.location == 1)
        #expect(stops.first?.alpha == 1, "外缘应与窗口底色完全融底")
        #expect(stops.last?.alpha == 0, "内缘应完全透明，与内容无缝衔接")
        for (index, stop) in stops.enumerated() {
            #expect(stop.location >= 0 && stop.location <= 1)
            #expect(stop.alpha >= 0 && stop.alpha <= 1)
            guard index > 0 else { continue }
            #expect(stop.location > stops[index - 1].location, "停靠点位置必须严格递增")
            #expect(stop.alpha <= stops[index - 1].alpha, "不透明度必须单调不增")
        }
    }

    @Test("常驻高度下边缘、控件中段与羽化带按点距定位")
    func standardHeightStops() {
        let stops = EdgeFadeCurve.stops(height: standardHeight)
        expectValid(stops)
        // 外缘紧邻 0，控件外缘位于 14pt 处，控件内缘位于 height - feather 处
        #expect(abs(stops[1].location - 14 / standardHeight) < 0.0001)
        #expect(stops[1].alpha == 0.93)
        let controlMid = stops[3]
        #expect(abs(controlMid.location - 32 / standardHeight) < 0.0001)
        #expect(controlMid.alpha == 0.91)
        let controlInner = stops[5]
        #expect(abs(controlInner.location - 50 / standardHeight) < 0.0001)
        #expect(controlInner.alpha == 0.62)
    }

    @Test("多行输入框增高时控件与羽化带仍按点距保持形状")
    func tallerHeightKeepsPointDistances() {
        let taller: CGFloat = 128
        let stops = EdgeFadeCurve.stops(height: taller)
        expectValid(stops)
        // 控件外缘仍在距外缘 14pt 处、控件内缘仍在距内容区 24pt 处
        #expect(abs(stops[1].location * taller - 14) < 0.0001)
        #expect(stops[1].alpha == 0.93)
        #expect(abs(stops[5].location * taller - (taller - 24)) < 0.0001)
        #expect(stops[5].alpha == 0.62)
        #expect(abs(stops.last!.location * taller - taller) < 0.0001)
    }

    @Test("极矮场景退化为按比例分布的平滑曲线而非空数组")
    func shortHeightDegradesGracefully() {
        for height in [CGFloat(0), 8, 20, WindowLayout.edgeVerticalInset + WindowLayout.edgeFadeFeather] {
            let stops = EdgeFadeCurve.stops(height: height)
            expectValid(stops)
            #expect(stops.count >= 5)
        }
    }

    @Test("自定义边距与羽化参数仍生成合法单调曲线")
    func customParameters() {
        let stops = EdgeFadeCurve.stops(height: 90, edgeInset: 10, feather: 18)
        expectValid(stops)
        #expect(abs(stops[1].location * 90 - 10) < 0.0001)
        #expect(abs(stops[5].location * 90 - (90 - 18)) < 0.0001)
    }
}

#endif
