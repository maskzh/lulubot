#if os(macOS)
import AppKit
import LuluBotCore
@testable import LuluBotDesign
import SwiftUI
import Testing

@Suite("表格渲染：宽表外框闭合、表头连续与窄表贴合")
@MainActor
struct TableBlockViewTests {
    /// 渲染视图到 1x RGB 位图，便于精确校验边框与表头像素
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

    private func luma(_ rep: NSBitmapImageRep, x: Int, y: Int) -> Int {
        guard let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { return 0 }
        return Int(round((color.redComponent + color.greenComponent + color.blueComponent) / 3 * 255))
    }

    @Test("超宽 6 列表格右侧外边框必须完整闭合，不能被滚动视口截断")
    func wideTableClosesRightBorder() {
        let table = TableBlockView(
            alignments: [.leading, .trailing, .leading, .trailing, .leading, .leading],
            header: ["账号目录", "5h 用量", "5h 重置", "7d 用量", "7d 重置", "状态"].map { AttributedString($0) },
            rows: [
                ["~/.claude0", "6%", "12-08 01:50 (3小时18分)", "18%", "12-12 09:00", "正常"].map { AttributedString($0) },
                ["~/.claude1", "59%", "12-08 01:20 (2小时48分)", "42%", "12-12 09:00", "正常"].map { AttributedString($0) },
                ["~/.claude2", "13%", "12-08 02:50 (4小时18分)", "21%", "12-12 09:00", "正常"].map { AttributedString($0) }
            ],
            chatFontSize: .medium
        )
        let padding = 16
        let containerWidth: CGFloat = 380
        let (rep, size) = renderBitmap(table.padding(CGFloat(padding)), width: containerWidth)
        let rightBorderX = Int(containerWidth) - padding - 1
        let topY = padding + 10
        let bottomY = Int(size.height) - padding - 10
        #expect(bottomY > topY + 20)

        // 检查右边框整条竖线（避开上下圆角）：每个采样点附近 2px 内必须有边框像素（亮度显著高于纯黑背景）
        var litCount = 0
        let sampleYs = stride(from: topY, through: bottomY, by: 4)
        var totalSamples = 0
        for y in sampleYs {
            totalSamples += 1
            let maxNearRightEdge = ((rightBorderX - 1)...(rightBorderX + 1)).map { luma(rep, x: $0, y: y) }.max() ?? 0
            if maxNearRightEdge >= 20 {
                litCount += 1
            }
        }
        #expect(litCount == totalSamples, "右边框未闭合：\(litCount)/\(totalSamples) 采样点有边框像素")
    }

    @Test("多行表头整行底色连续覆盖，不在单行列留白")
    func multilineHeaderBackgroundCoversFullRowHeight() {
        let table = TableBlockView(
            alignments: [.leading, .trailing, .leading],
            header: [AttributedString("两行\n表头"), AttributedString("5h"), AttributedString("备注")],
            rows: [
                [AttributedString("~/.claude0"), AttributedString("6%"), AttributedString("较长说明文案超过表头宽度")]
            ],
            chatFontSize: .medium
        )
        let padding = 16
        let (rep, _) = renderBitmap(table.padding(CGFloat(padding)), width: 420)
        // 在最后一列（"备注"右侧空白区，文字右方但在表头内）纵向采样表头顶部与底部，确认整高铺满底色
        let sampleX = 240
        let headerTopY = padding + 4
        let headerBottomY = padding + 34
        let topLuma = luma(rep, x: sampleX, y: headerTopY)
        let bottomLuma = luma(rep, x: sampleX, y: headerBottomY)
        #expect(topLuma >= 10, "多行表头右侧列顶部缺底色：luma=\(topLuma)")
        #expect(bottomLuma >= 10, "多行表头右侧列底部缺底色：luma=\(bottomLuma)")
    }

    @Test("2 列窄表格紧凑贴合内容，不被宽容器拉宽")
    func narrowTableHugsContentWidth() {
        let table = TableBlockView(
            alignments: [.leading, .trailing],
            header: [AttributedString("项目"), AttributedString("数值")],
            rows: [
                [AttributedString("延迟"), AttributedString("12ms")],
                [AttributedString("状态"), AttributedString("正常")]
            ],
            chatFontSize: .medium
        )
        let host = NSHostingView(rootView: table)
        let fit = host.fittingSize
        #expect(fit.width > 100 && fit.width < 240, "窄表格应贴合内容宽度，实际 width=\(fit.width)")
    }
}
#endif
