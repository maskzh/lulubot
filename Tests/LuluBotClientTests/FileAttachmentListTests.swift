import CoreGraphics
import Foundation
import LuluBotCore
@testable import LuluBotDesign
import SwiftUI
import Testing
#if canImport(AppKit)
import AppKit
#endif

@Suite("回复文件卡片单行横向滚动")
struct FileAttachmentListTests {
    private func makeFiles(_ count: Int) -> [MediaReference] {
        (1...max(1, count)).prefix(count).map { index in
            MediaReference(kind: .file, title: "file-\(index).swift", url: URL(fileURLWithPath: "/tmp/file-\(index).swift"))
        }
    }

    #if canImport(AppKit)
    @MainActor
    @Test("任意数量文件在任意容器宽度下均保持单行高度且不换行")
    func keepsSingleRowHeightAcrossCountsAndWidths() {
        func measuredHeight(count: Int, width: CGFloat) -> CGFloat {
            let view = FileAttachmentList(items: makeFiles(count)) { _ in }
                .frame(width: width)
            let host = NSHostingController(rootView: view)
            return host.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height
        }

        let singleHeight = measuredHeight(count: 1, width: 589)
        #expect(singleHeight > 0)
        // 窄容器（360pt）与宽容器（720pt）放 6 个文件都保持单行等高，不折行也不出现折叠按钮行
        #expect(abs(measuredHeight(count: 2, width: 360) - singleHeight) < 1)
        #expect(abs(measuredHeight(count: 6, width: 360) - singleHeight) < 1)
        #expect(abs(measuredHeight(count: 6, width: 720) - singleHeight) < 1)
    }
    #endif
}
