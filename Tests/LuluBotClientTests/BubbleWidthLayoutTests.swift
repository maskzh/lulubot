#if os(macOS)
import AppKit
import LuluBotCore
@testable import LuluBotDesign
import SwiftUI
import Testing

@Suite("气泡宽度布局：与输入框等宽对齐且短消息自然收紧")
@MainActor
struct BubbleWidthLayoutTests {
    /// 与 Mac 宽屏输入框一致的容器宽度（WindowLayout.maxContentWidth）
    private static let containerWidth: CGFloat = 720
    /// 像素判定阈值（相对纯黑背景的亮度差）
    private static let litThreshold = 4
    /// 中文折行时行尾允许的单字余量（含标点避头尾）
    private static let cjkWrapSlack = 20

    /// 渲染视图到 1x RGB 位图，便于精确测量气泡渲染边界
    private func renderBitmap<V: View>(_ view: V, width: CGFloat) -> (rep: NSBitmapImageRep, size: CGSize) {
        let wrapped = view
            .frame(width: width, alignment: .leading)
            .background(Color.black)
            .environment(\.colorScheme, .dark)
        let host = NSHostingView(rootView: wrapped)
        host.appearance = NSAppearance(named: .darkAqua)
        let height = ceil(host.fittingSize.height)
        let bounds = NSRect(x: 0, y: 0, width: width, height: max(1, height))
        host.frame = bounds
        host.layoutSubtreeIfNeeded()
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(bounds.width),
            pixelsHigh: Int(bounds.height),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )!
        host.cacheDisplay(in: bounds, to: rep)
        return (rep, bounds.size)
    }

    /// 读取原始位图字节求得最大通道值，避免逐像素 NSColor 转换长期占用主线程
    private func maxChannel(
        _ rep: NSBitmapImageRep,
        data: UnsafePointer<UInt8>,
        x: Int,
        y: Int
    ) -> Int {
        let bytesPerPixel = rep.bitsPerPixel / 8
        let offset = y * rep.bytesPerRow + x * bytesPerPixel
        let isAlphaFirst = rep.bitmapFormat.contains(.alphaFirst)
        let alphaIndex = isAlphaFirst ? 0 : 3
        let colorIndex = isAlphaFirst ? 1 : 0
        let alpha = Int(data[offset + alphaIndex])
        guard alpha > 0 else { return 0 }
        let raw = max(
            Int(data[offset + colorIndex]),
            Int(data[offset + colorIndex + 1]),
            Int(data[offset + colorIndex + 2])
        )
        // 位图默认存储预乘 alpha，按直通色口径还原（与 NSColor 组件一致）
        if !rep.bitmapFormat.contains(.alphaNonpremultiplied), alpha != 255 {
            return Int((Double(raw) * 255.0 / Double(alpha)).rounded())
        }
        return raw
    }

    /// 扫描指定水平与垂直区间内非背景像素的 [minX, maxX]（含）
    private func litHorizontalBounds(
        in rep: NSBitmapImageRep,
        xRange: ClosedRange<Int>,
        yRange: ClosedRange<Int>
    ) -> (minX: Int, maxX: Int)? {
        guard let data = rep.bitmapData else { return nil }
        var minX = Int.max
        var maxX = Int.min
        for y in yRange {
            for x in xRange where maxChannel(rep, data: data, x: x, y: y) >= Self.litThreshold {
                if x < minX { minX = x }
                if x > maxX { maxX = x }
            }
        }
        guard minX <= maxX else { return nil }
        return (minX, maxX)
    }

    private func makeBot(name: String = "Lulu") -> Bot {
        Bot(id: "bot-bubble-test", name: name, agentId: "codex", workspacePath: "/tmp/bubble-test")
    }

    // MARK: - 用户消息气泡

    @Test("用户短消息气泡按内容自然收紧并右对齐，不撑满容器")
    func userShortMessageHugsContentAndAlignsTrailing() {
        let view = UserMessageView(
            prompt: "你好",
            segments: nil,
            date: Date(timeIntervalSince1970: 0)
        )
        let width = Self.containerWidth
        let (rep, size) = renderBitmap(view, width: width)
        let midY = Int(size.height / 2)
        let bounds = litHorizontalBounds(in: rep, xRange: 0...(Int(width) - 1), yRange: midY...midY)
        #expect(bounds != nil)
        if let bounds {
            let renderedWidth = bounds.maxX - bounds.minX + 1
            #expect(renderedWidth < 120, "短消息气泡应自然收紧，实际宽度=\(renderedWidth)")
            #expect(bounds.maxX >= Int(width) - 2, "短消息气泡右缘应对齐容器右缘，实际 maxX=\(bounds.maxX)")
        }
    }

    @Test("用户长消息气泡最大宽度与输入框本体等宽，不侵入左侧加号区域")
    func userLongMessageExpandsToComposerFieldWidth() {
        let longText = String(repeating: "这是一段足够长的用户消息用于验证气泡展开到与输入框本体完全等宽", count: 6)
        let view = UserMessageView(
            prompt: longText,
            segments: nil,
            date: Date(timeIntervalSince1970: 0)
        )
        let width = Self.containerWidth
        let expectedLeading = DS.Bubble.userLeadingInset
        let (rep, size) = renderBitmap(view, width: width)
        let midY = Int(size.height / 2)
        let bounds = litHorizontalBounds(in: rep, xRange: 0...(Int(width) - 1), yRange: midY...midY)
        #expect(bounds != nil)
        if let bounds {
            #expect(bounds.minX >= Int(floor(expectedLeading)) - 1, "长消息气泡左缘不应侵入左侧加号区域（期望 >= \(expectedLeading)），实际 minX=\(bounds.minX)")
            #expect(bounds.minX <= Int(ceil(expectedLeading)) + Self.cjkWrapSlack, "长消息气泡左缘应对齐输入框本体左缘（期望 ≈ \(expectedLeading)），实际 minX=\(bounds.minX)")
            #expect(bounds.maxX >= Int(width) - 2, "长消息气泡右缘应对齐容器右缘，实际 maxX=\(bounds.maxX)")
        }
    }

    @Test("用户含内联胶囊的长消息同样对齐输入框本体宽度且不侵入加号区域")
    func userLongMessageWithInlineTokenExpandsToComposerFieldWidth() {
        let token = InlineToken(kind: .file, title: "report.md", symbol: "doc", detail: "/tmp/report.md")
        let segments: [MessageSegment] = [
            .token(token),
            .text(" " + String(repeating: "请帮我详细审查这份文档中的所有布局与样式细节", count: 5))
        ]
        let view = UserMessageView(
            prompt: segments.plainText,
            segments: segments,
            date: Date(timeIntervalSince1970: 0)
        )
        let width = Self.containerWidth
        let expectedLeading = DS.Bubble.userLeadingInset
        let (rep, size) = renderBitmap(view, width: width)
        let midY = Int(size.height / 2)
        let bounds = litHorizontalBounds(in: rep, xRange: 0...(Int(width) - 1), yRange: midY...midY)
        #expect(bounds != nil)
        if let bounds {
            #expect(bounds.minX >= Int(floor(expectedLeading)) - 1, "含胶囊长消息左缘不应侵入左侧加号区域（期望 >= \(expectedLeading)），实际 minX=\(bounds.minX)")
            #expect(bounds.minX <= Int(ceil(expectedLeading)) + Self.cjkWrapSlack, "含胶囊长消息左缘应对齐输入框本体左缘（期望 ≈ \(expectedLeading)），实际 minX=\(bounds.minX)")
            #expect(bounds.maxX >= Int(width) - 2, "含胶囊长消息右缘应对齐容器右缘，实际 maxX=\(bounds.maxX)")
        }
    }

    @Test("用户消息悬停操作栏在极短、中等与满宽长消息下均严格位于气泡左外侧，不重叠也不越界")
    func userHoverActionBarStaysOutsideBubbleLeadingEdge() {
        let cases: [(label: String, prompt: String)] = [
            ("极短消息", "好"),
            ("中等消息", "这是一条中等长度的用户消息，用来验证悬停操作栏位置"),
            ("满宽长消息", String(repeating: "这是一段足够长的用户消息用于验证气泡展开到与输入框本体完全等宽", count: 6))
        ]
        let width = Self.containerWidth
        let leadingInset = Int(ceil(DS.Bubble.userLeadingInset))
        let minGap = Int(floor(DS.Spacing.xs))

        for testCase in cases {
            let idleView = UserMessageView(
                prompt: testCase.prompt,
                segments: nil,
                date: Date(timeIntervalSince1970: 0),
                isInitiallyHovering: false,
                onQuote: { _ in }
            )
            let hoverView = UserMessageView(
                prompt: testCase.prompt,
                segments: nil,
                date: Date(timeIntervalSince1970: 0),
                isInitiallyHovering: true,
                onQuote: { _ in }
            )

            let (idleRep, idleSize) = renderBitmap(idleView, width: width)
            let (hoverRep, hoverSize) = renderBitmap(hoverView, width: width)

            #expect(Int(idleSize.height) == Int(hoverSize.height), "\(testCase.label)：悬停前后行高不应变化")

            let fullYRange = 0...(Int(idleSize.height) - 1)
            let bubbleBounds = litHorizontalBounds(in: idleRep, xRange: 0...(Int(width) - 1), yRange: fullYRange)
            #expect(bubbleBounds != nil, "\(testCase.label)：未检测到气泡像素")
            guard let bubble = bubbleBounds else { continue }

            // 悬停时操作栏必须出现在气泡左外侧留白区（0 ..< bubble.minX）
            #expect(bubble.minX >= leadingInset - 1, "\(testCase.label)：气泡左缘不应小于左侧留白")
            let barBounds = litHorizontalBounds(in: hoverRep, xRange: 0...(bubble.minX - 1), yRange: fullYRange)
            #expect(barBounds != nil, "\(testCase.label)：气泡左外侧未渲染悬停操作栏（按钮可能重叠进气泡内部）")
            if let bar = barBounds {
                #expect(bar.minX >= 0, "\(testCase.label)：操作栏不应超出容器左边界，实际 minX=\(bar.minX)")
                #expect(
                    bar.minX >= bubble.minX - leadingInset - 1,
                    "\(testCase.label)：操作栏左缘应落在 userLeadingInset(\(leadingInset)) 内，bubble.minX=\(bubble.minX), bar.minX=\(bar.minX)"
                )
                #expect(
                    bar.maxX <= bubble.minX - minGap + 1,
                    "\(testCase.label)：操作栏右缘应距气泡左缘至少 \(minGap)pt，bubble.minX=\(bubble.minX), bar.maxX=\(bar.maxX)"
                )
            }

            // 直接比较底层 RGBA 字节，避免对数万像素反复创建 NSColor 阻塞主线程测试队列
            var differingPixels = 0
            if let idleData = idleRep.bitmapData, let hoverData = hoverRep.bitmapData {
                let bpr = idleRep.bytesPerRow
                let bpp = idleRep.bitsPerPixel / 8
                for y in fullYRange {
                    let rowOffset = y * bpr
                    for x in bubble.minX...bubble.maxX {
                        let idx = rowOffset + x * bpp
                        if idleData[idx] != hoverData[idx]
                            || idleData[idx + 1] != hoverData[idx + 1]
                            || idleData[idx + 2] != hoverData[idx + 2]
                            || idleData[idx + 3] != hoverData[idx + 3] {
                            differingPixels += 1
                        }
                    }
                }
            }
            #expect(differingPixels == 0, "\(testCase.label)：气泡区域在悬停后出现 \(differingPixels) 个差异像素（按钮重叠或气泡被压缩）")
        }
    }
}
#endif
