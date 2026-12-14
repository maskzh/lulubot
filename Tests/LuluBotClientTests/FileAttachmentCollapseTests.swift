import Foundation
import LuluBotCore
@testable import LuluBotDesign
import Testing

@Suite("回复文件卡片折叠")
struct FileAttachmentCollapseTests {
    private func makeFiles(_ count: Int) -> [MediaReference] {
        (1...max(1, count)).prefix(count).map { index in
            MediaReference(kind: .file, title: "file-\(index).swift", url: URL(fileURLWithPath: "/tmp/file-\(index).swift"))
        }
    }

    @Test("不超过 2 个文件时不折叠，全部展示")
    func doesNotCollapseUpToTwoFiles() {
        for count in 0...2 {
            let files = makeFiles(count)
            #expect(!FileAttachmentCollapse.isCollapsible(count: files.count))
            #expect(FileAttachmentCollapse.hiddenCount(total: files.count) == 0)
            #expect(FileAttachmentCollapse.visibleItems(files, isExpanded: false) == files)
            #expect(FileAttachmentCollapse.visibleItems(files, isExpanded: true) == files)
        }
    }

    @Test("超过 2 个文件时默认只展示前 2 个，展开后展示全部")
    func collapsesBeyondTwoFiles() {
        let files = makeFiles(5)
        #expect(FileAttachmentCollapse.isCollapsible(count: files.count))
        #expect(FileAttachmentCollapse.hiddenCount(total: files.count) == 3)
        #expect(FileAttachmentCollapse.visibleItems(files, isExpanded: false).map(\.title) == ["file-1.swift", "file-2.swift"])
        #expect(FileAttachmentCollapse.visibleItems(files, isExpanded: true) == files)
    }

    @Test("展开与收起文案覆盖中英文及单复数")
    func toggleTitlesCoverZhAndEn() {
        #expect(FileAttachmentCollapse.toggleTitle(total: 3, isExpanded: false, language: .zhHans) == "展开其余 1 个文件")
        #expect(FileAttachmentCollapse.toggleTitle(total: 5, isExpanded: false, language: .zhHans) == "展开其余 3 个文件")
        #expect(FileAttachmentCollapse.toggleTitle(total: 5, isExpanded: true, language: .zhHans) == "收起")

        #expect(FileAttachmentCollapse.toggleTitle(total: 3, isExpanded: false, language: .en) == "Show 1 more file")
        #expect(FileAttachmentCollapse.toggleTitle(total: 5, isExpanded: false, language: .en) == "Show 3 more files")
        #expect(FileAttachmentCollapse.toggleTitle(total: 5, isExpanded: true, language: .en) == "Show less")
    }
}
