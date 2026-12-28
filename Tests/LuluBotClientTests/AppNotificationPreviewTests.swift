#if os(macOS)
import Foundation
import Testing
@testable import LuluBot

@MainActor
@Suite("系统通知 Markdown 摘要")
struct AppNotificationPreviewTests {
    @Test("复用 MarkdownDocument 纯文本预览并保留截断省略号与长度上限语义")
    func reusesSharedPreviewWithEllipsis() {
        let short = "## 标题\n\n**完成** [文档](https://example.com/page)"
        #expect(AppNotificationService.plainPreview(from: short, limit: 140) == "标题 完成 文档")

        let exact = String(repeating: "字", count: 140)
        #expect(AppNotificationService.plainPreview(from: exact, limit: 140) == exact)

        let long = "## 标题\n\n" + String(repeating: "字", count: 200)
        let truncated = AppNotificationService.plainPreview(from: long, limit: 140)
        #expect(truncated.count == 141)
        #expect(truncated == "标题 " + String(repeating: "字", count: 137) + "…")
        #expect(!truncated.contains("##"))

        // 恰好 limit 个字符后紧跟空格和下一句，放不下「空格 + 下一字符」也必须带省略号
        let boundary = String(repeating: "字", count: 140) + " 下一句"
        let boundaryPreview = AppNotificationService.plainPreview(from: boundary, limit: 140)
        #expect(boundaryPreview == String(repeating: "字", count: 140) + "…")
    }
}
#endif
