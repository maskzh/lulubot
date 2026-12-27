#if os(macOS)
import AppKit
import LuluBotCore
@testable import LuluBotDesign
import SwiftUI
import Testing

@Suite("任务状态行对齐：已停止 / 投递失败右对齐紧贴用户消息")
@MainActor
struct TaskStatusFooterAlignmentTests {
    /// 与 Mac 宽屏输入框一致的容器宽度（WindowLayout.maxContentWidth）
    private static let containerWidth: CGFloat = 720
    /// 像素判定阈值（相对纯黑背景的亮度差）
    private static let litThreshold = 4

    /// 渲染视图到 1x RGB 位图；外层用 .leading 模拟双端行单元格的默认左对齐容器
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

    private func maxChannel(_ rep: NSBitmapImageRep, x: Int, y: Int) -> Int {
        guard let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { return 0 }
        return max(Int(round(color.redComponent * 255)), Int(round(color.greenComponent * 255)), Int(round(color.blueComponent * 255)))
    }

    /// 扫描指定区间内非背景像素的 [minX, maxX]（含）
    private func litHorizontalBounds(
        in rep: NSBitmapImageRep,
        xRange: ClosedRange<Int>,
        yRange: ClosedRange<Int>
    ) -> (minX: Int, maxX: Int)? {
        var minX = Int.max
        var maxX = Int.min
        for y in yRange {
            for x in xRange where maxChannel(rep, x: x, y: y) >= Self.litThreshold {
                if x < minX { minX = x }
                if x > maxX { maxX = x }
            }
        }
        guard minX <= maxX else { return nil }
        return (minX, maxX)
    }

    private func makeTask(status: DispatchTaskStatus, errorMessage: String? = nil) -> DispatchTask {
        DispatchTask(
            id: "task-status-\(status)",
            botId: "bot-footer-test",
            botName: "Lulu",
            prompt: "测试状态行",
            threadId: "bot-footer-test",
            createdAt: Date(timeIntervalSince1970: 0),
            status: status,
            errorMessage: errorMessage
        )
    }

    private func makeNoticeRow(task: DispatchTask) -> TranscriptDisplayRow {
        TranscriptDisplayRow(
            id: "notice-\(task.id)",
            kind: .notice(task: task),
            block: TranscriptBlock(role: .notice, entryId: task.id, taskId: task.id, speaker: task.botId)
        )
    }

    private func assertTrailingAligned<V: View>(_ view: V, label: String) {
        let width = Self.containerWidth
        // 最右元素是固定 22pt 热区内的重试图标，字形距按钮右缘有内缩，允许不超过一个按钮尺寸的余量
        let iconSlotSlack = Int(ceil(DS.Control.smallIconButtonSize))
        let (rep, size) = renderBitmap(view, width: width)
        let bounds = litHorizontalBounds(in: rep, xRange: 0...(Int(width) - 1), yRange: 0...(Int(size.height) - 1))
        #expect(bounds != nil, "\(label)：未检测到状态行像素")
        if let bounds {
            #expect(bounds.maxX >= Int(width) - 1 - iconSlotSlack, "\(label)：右缘应对齐容器右缘，实际 maxX=\(bounds.maxX)")
            #expect(bounds.minX > Int(width) / 4, "\(label)：不应左对齐，实际 minX=\(bounds.minX)")
        }
    }

    @Test("TaskStatusFooter「已停止」右对齐紧贴容器右侧")
    func cancelledFooterAlignsTrailing() {
        let task = makeTask(status: .cancelled)
        assertTrailingAligned(TaskStatusFooter(task: task) {}, label: "已停止 footer")
    }

    @Test("TaskStatusFooter「投递失败」带错误文案时右对齐且不超出容器右缘")
    func failedFooterAlignsTrailing() {
        let task = makeTask(status: .failed, errorMessage: "模型调用失败：请求超时，请稍后重试")
        assertTrailingAligned(TaskStatusFooter(task: task) {}, label: "投递失败 footer")
    }

    @Test("TranscriptRowBody 的 .notice 行在默认左对齐容器中右对齐（已停止与投递失败）")
    func noticeRowAlignsTrailingInLeadingContainer() {
        let cancelled = makeTask(status: .cancelled)
        let failed = makeTask(status: .failed, errorMessage: "投递失败：远端不可用")
        for task in [cancelled, failed] {
            let body = TranscriptRowBody(
                row: makeNoticeRow(task: task),
                senderBot: nil,
                chatFontSize: .medium,
                onRetryTask: { _ in },
                onJumpToTarget: { _ in }
            ) {
                EmptyView()
            }
            assertTrailingAligned(body, label: "notice 行 \(task.status)")
        }
    }
}
#endif
