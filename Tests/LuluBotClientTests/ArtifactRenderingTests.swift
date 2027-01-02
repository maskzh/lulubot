import CoreGraphics
import Foundation
import Testing
@testable import LuluBotClient
@testable import LuluBotCore
@testable import LuluBotDesign
import LuluBotKit

/// 渲染防坑回归：图片内联 / 非图片走卡片 / canonical key 行高 / 元数据失效刷新 / 跨服过滤
@MainActor
@Suite("制品对话流渲染与跨服过滤")
struct ArtifactRenderingTests {
    private func imageMeta(id: String, width: Int = 800, height: Int = 600) -> ArtifactMeta {
        ArtifactMeta(
            id: id,
            kind: ArtifactKind.image,
            title: "猫",
            currentVersion: 1,
            versions: [ArtifactVersion(
                version: 1,
                fileCount: 1,
                totalBytes: 1024,
                mimeType: "image/png",
                width: width,
                height: height
            )],
            updatedAt: Date(timeIntervalSince1970: 100)
        )
    }

    private func videoMeta(id: String, durationMs: Int = 65_000) -> ArtifactMeta {
        ArtifactMeta(
            id: id,
            kind: ArtifactKind.video,
            title: "片段",
            currentVersion: 2,
            versions: [ArtifactVersion(
                version: 2,
                fileCount: 1,
                totalBytes: 4096,
                mimeType: "video/mp4",
                durationMs: durationMs
            )]
        )
    }

    private func webMeta(id: String) -> ArtifactMeta {
        ArtifactMeta(
            id: id,
            kind: ArtifactKind.web,
            title: "网页",
            currentVersion: 1,
            versions: [ArtifactVersion(version: 1, fileCount: 2, totalBytes: 2048)]
        )
    }

    private func replyTask(id: String, text: String) -> DispatchTask {
        var task = DispatchTask(
            id: id,
            botId: "a",
            botName: "Lulu",
            prompt: "生成",
            threadId: "a",
            createdAt: Date(timeIntervalSince1970: 100)
        )
        task.status = .completed
        task.reply = TaskReply(text: text, createdAt: Date(timeIntervalSince1970: 101))
        return task
    }

    private func waitUntil(timeout: Duration = .seconds(30), condition: @MainActor () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    @Test("行高尺寸只从图片制品 meta 读取且以 canonicalURLString 为 key，缺失或非图片不产生条目")
    func artifactImagePixelSizesKeyedByCanonicalURL() {
        let blocks: [MarkdownBlock] = [
            .image(alt: "猫", url: URL(string: "artifact://img-1")!),
            .image(alt: "猫旧版", url: URL(string: "artifact://img-1/v1")!),
            .image(alt: "视频", url: URL(string: "artifact://vid-1")!),
            .image(alt: "缺失", url: URL(string: "artifact://missing")!),
            .blockQuote([.image(alt: "嵌套", url: URL(string: "artifact://img-2")!)])
        ]
        let metas: [String: ArtifactMeta] = [
            "img-1": imageMeta(id: "img-1", width: 800, height: 600),
            "img-2": imageMeta(id: "img-2", width: 320, height: 240),
            "vid-1": videoMeta(id: "vid-1")
        ]
        let sizes = BotConversationModel.artifactImagePixelSizes(in: blocks, artifactMetas: metas)
        #expect(sizes["artifact://img-1"] == CGSize(width: 800, height: 600))
        #expect(sizes["artifact://img-1/v1"] == CGSize(width: 800, height: 600))
        #expect(sizes["artifact://img-2"] == CGSize(width: 320, height: 240))
        #expect(sizes["artifact://vid-1"] == nil)
        #expect(sizes["artifact://missing"] == nil)
        // 不再以 url.path 作 key，避免不同 scheme/主机路径撞 key
        #expect(sizes["/img-1"] == nil)
    }

    @Test("内联制品图片由镜像元数据驱动目标版本与入口文件，缺失或版本不存在返回 nil")
    func inlineArtifactImageResolutionUsesMirrorMeta() {
        let v1 = ArtifactVersion(
            version: 1, entryFile: "content-v1.png", fileCount: 1, totalBytes: 10,
            mimeType: "image/png", width: 800, height: 600
        )
        let v2 = ArtifactVersion(
            version: 2, entryFile: "content-v2.png", fileCount: 1, totalBytes: 20,
            mimeType: "image/png", width: 400, height: 300
        )
        let meta = ArtifactMeta(
            id: "img-1", kind: ArtifactKind.image, title: "猫", currentVersion: 2,
            versions: [v1, v2], updatedAt: Date(timeIntervalSince1970: 100)
        )

        let latest = ArtifactInlineImageResolver.resolve(reference: ArtifactReference(id: "img-1"), meta: meta)
        #expect(latest?.reference == ArtifactReference(id: "img-1", version: 2, assetPath: "content-v2.png"))
        #expect(latest?.pixelSize == CGSize(width: 400, height: 300))

        let pinned = ArtifactInlineImageResolver.resolve(reference: ArtifactReference(id: "img-1", version: 1), meta: meta)
        #expect(pinned?.reference == ArtifactReference(id: "img-1", version: 1, assetPath: "content-v1.png"))
        #expect(pinned?.pixelSize == CGSize(width: 800, height: 600))

        let withAsset = ArtifactInlineImageResolver.resolve(
            reference: ArtifactReference(id: "img-1", assetPath: "assets/custom.png"),
            meta: meta
        )
        #expect(withAsset?.reference == ArtifactReference(id: "img-1", version: 2, assetPath: "assets/custom.png"))

        // 制品已删除（meta 缺失）或指定版本不存在时必须返回 nil，由视图清空旧图并展示缺失占位
        #expect(ArtifactInlineImageResolver.resolve(reference: ArtifactReference(id: "img-1"), meta: nil) == nil)
        #expect(ArtifactInlineImageResolver.resolve(reference: ArtifactReference(id: "img-1", version: 3), meta: meta) == nil)
    }

    @Test("正文分段只保留图片制品内联，视频与网页转卡片；meta 缺失时保留图片占位")
    func replySegmentsFilterNonImageArtifacts() {
        let metas: [String: ArtifactMeta] = [
            "img-1": imageMeta(id: "img-1"),
            "vid-1": videoMeta(id: "vid-1"),
            "web-1": webMeta(id: "web-1")
        ]
        let imageOnly = TranscriptRowBuilder.replySegments(
            text: "![猫](artifact://img-1)",
            blocks: MarkdownDocument.parse("![猫](artifact://img-1)"),
            artifactMetas: metas
        )
        guard case .image(_, let keepURL)? = imageOnly.first else {
            Issue.record("图片制品应保留为内联图片段：\(imageOnly)")
            return
        }
        #expect(keepURL.absoluteString == "artifact://img-1")

        let video = TranscriptRowBuilder.replySegments(
            text: "![片段](artifact://vid-1)",
            blocks: MarkdownDocument.parse("![片段](artifact://vid-1)"),
            artifactMetas: metas
        )
        #expect(!video.contains { if case .image = $0 { true } else { false } })

        let web = TranscriptRowBuilder.replySegments(
            text: "![网页](artifact://web-1)",
            blocks: MarkdownDocument.parse("![网页](artifact://web-1)"),
            artifactMetas: metas
        )
        #expect(!web.contains { if case .image = $0 { true } else { false } })

        // 元数据缺失（制品已删除或尚未同步）时仍保留图片段，由视图给固定高度占位
        let missing = TranscriptRowBuilder.replySegments(
            text: "![已删](artifact://gone)",
            blocks: MarkdownDocument.parse("![已删](artifact://gone)"),
            artifactMetas: metas
        )
        #expect(missing.contains { if case .image = $0 { true } else { false } })
    }

    @Test("非图片 ![alt](artifact://id) 转为卡片并补齐类型/版本/时长，普通链接补齐元数据")
    func enrichedArtifactLinksConvertsNonImageAndEnrichesMetadata() throws {
        let text = "![片段](artifact://vid-1)\n\n[网页](artifact://web-1)\n\n![猫](artifact://img-1)"
        let blocks = MarkdownDocument.parse(text)
        let metas: [String: ArtifactMeta] = [
            "img-1": imageMeta(id: "img-1"),
            "vid-1": videoMeta(id: "vid-1", durationMs: 65_000),
            "web-1": webMeta(id: "web-1")
        ]
        let links = TranscriptRowBuilder.enrichedArtifactLinks(from: text, blocks: blocks, artifactMetas: metas)
        #expect(!links.contains { $0.reference.id == "img-1" })
        let video = try #require(links.first { $0.reference.id == "vid-1" })
        #expect(video.kind == ArtifactKind.video)
        #expect(video.currentVersion == 2)
        #expect(video.durationMs == 65_000)
        #expect(video.title == "片段")
        let web = try #require(links.first { $0.reference.id == "web-1" })
        #expect(web.kind == ArtifactKind.web)
        #expect(web.currentVersion == 1)
        #expect(web.durationMs == nil)
    }

    @Test("ArtifactPresentation 按 kind 分派图标，未知类型回退通用文件")
    func presentationMapsKind() {
        #expect(ArtifactPresentation(kind: ArtifactKind.web) == .web)
        #expect(ArtifactPresentation(kind: ArtifactKind.web).symbolName == "safari")
        #expect(ArtifactPresentation(kind: ArtifactKind.image) == .image)
        #expect(ArtifactPresentation(kind: ArtifactKind.image).symbolName == "photo")
        #expect(ArtifactPresentation(kind: ArtifactKind.video) == .video)
        #expect(ArtifactPresentation(kind: ArtifactKind.video).symbolName == "video")
        #expect(ArtifactPresentation(kind: "pdf") == .file(kind: "pdf"))
        #expect(ArtifactPresentation(kind: "pdf").symbolName == "doc")
    }

    @Test("对话模型注入所属连接元数据：图片内联带尺寸、视频走卡片，元数据移除后刷新失效行高")
    func modelResolvesArtifactMetasAndRefreshesOnArtifactsChange() async throws {
        final class MetaBox: @unchecked Sendable {
            var metas: [String: ArtifactMeta]
            init(_ metas: [String: ArtifactMeta]) { self.metas = metas }
        }
        let box = MetaBox([
            "img-1": imageMeta(id: "img-1", width: 800, height: 600),
            "vid-1": videoMeta(id: "vid-1", durationMs: 65_000),
            "web-1": webMeta(id: "web-1")
        ])
        let text = "看图：\n\n![猫](artifact://img-1)\n\n![片段](artifact://vid-1)\n\n[网页](artifact://web-1)"
        let model = BotConversationModel(
            botId: "a",
            fileExists: { _ in true },
            showsReplyActions: false,
            artifactMetaProvider: { box.metas[$0] }
        )
        model.update(tasks: [replyTask(id: "t1", text: text)])

        let prepared = await waitUntil {
            model.displayRows.contains { row in
                if case .replyBlock(_, let block, _) = row.kind,
                   case .image(_, let url) = block, url.absoluteString == "artifact://img-1" { return true }
                return false
            } && model.displayRows.contains { row in
                if case .replyArtifacts(_, let items) = row.kind {
                    return items.contains { $0.reference.id == "vid-1" }
                }
                return false
            }
        }
        #expect(prepared)

        let imageRow = try #require(model.displayRows.first { row in
            if case .replyBlock(_, let block, _) = row.kind,
               case .image(_, let url) = block, url.absoluteString == "artifact://img-1" { return true }
            return false
        })
        guard case .replyBlock(_, _, let pixelSizes) = imageRow.kind else {
            Issue.record("应为图片块行")
            return
        }
        #expect(pixelSizes["artifact://img-1"] == CGSize(width: 800, height: 600))

        let artifactRow = try #require(model.displayRows.first { row in
            if case .replyArtifacts = row.kind { return true }
            return false
        })
        guard case .replyArtifacts(_, let items) = artifactRow.kind else {
            Issue.record("应为制品卡片行")
            return
        }
        #expect(!items.contains { $0.reference.id == "img-1" })
        let videoItem = try #require(items.first { $0.reference.id == "vid-1" })
        #expect(videoItem.kind == ArtifactKind.video)
        #expect(videoItem.durationMs == 65_000)
        #expect(items.contains { $0.reference.id == "web-1" && $0.kind == ArtifactKind.web })

        // 制品元数据变化（被删除）后调用 refreshArtifacts 应使受影响条目行高缓存失效
        box.metas.removeValue(forKey: "img-1")
        model.refreshArtifacts()
        let refreshed = await waitUntil {
            guard let row = model.displayRows.first(where: { row in
                if case .replyBlock(_, let block, _) = row.kind,
                   case .image(_, let url) = block, url.absoluteString == "artifact://img-1" { return true }
                return false
            }), case .replyBlock(_, _, let pixelSizes) = row.kind else { return false }
            return pixelSizes["artifact://img-1"] == nil
        }
        #expect(refreshed)
    }

    @Test("镜像 artifacts 事件更新后可查询并移除，支持按 (serverId, artifactId) 跨服过滤")
    func artifactModelAggregatesAcrossServersAndFiltersByServer() async throws {
        let pool = ServerConnectionPool<ConversationModels>(
            clientKind: .mobile,
            cache: nil,
            chatFontSize: .mobile,
            showsReplyActions: false
        )
        defer { pool.stopAll() }
        pool.sync(addresses: ["127.0.0.1:1", "127.0.0.1:2"])
        let first = try #require(pool.connections.first)
        let second = try #require(pool.connections.sorted { $0.id < $1.id }.last)
        #expect(first.id != second.id)
        first.session.mirror.apply(.artifacts([
            ArtifactMeta(
                id: "shared-id", kind: ArtifactKind.web, title: "甲网页",
                currentVersion: 1, versions: [ArtifactVersion(version: 1, fileCount: 1, totalBytes: 10)],
                updatedAt: Date(timeIntervalSince1970: 200)
            ),
            imageMeta(id: "img-a")
        ]))
        second.session.mirror.apply(.artifacts([
            ArtifactMeta(
                id: "shared-id", kind: ArtifactKind.video, title: "乙视频",
                currentVersion: 1, versions: [ArtifactVersion(version: 1, fileCount: 1, totalBytes: 10, durationMs: 5_000)],
                updatedAt: Date(timeIntervalSince1970: 300)
            )
        ]))

        let model = ArtifactModel<ConversationModels>(pool: pool)
        let entries = model.allEntries
        #expect(entries.count == 3)
        #expect(Set(entries.map(\.id)).count == 3)
        #expect(entries.contains { $0.id == "\(first.id)::shared-id" && $0.meta.title == "甲网页" })
        #expect(entries.contains { $0.id == "\(second.id)::shared-id" && $0.meta.title == "乙视频" })
        #expect(entries.first?.meta.id == "shared-id" && entries.first?.serverId == second.id)

        model.selectedServerId = first.id
        #expect(model.allEntries.map(\.id).sorted() == ["\(first.id)::img-a", "\(first.id)::shared-id"].sorted())

        model.selectedServerId = nil
        model.selectedKind = .video
        #expect(model.visibleEntries.map(\.meta.title) == ["乙视频"])
        #expect(model.count(for: .all) == 3)
        #expect(model.count(for: .web) == 1)
        #expect(model.count(for: .image) == 1)
        #expect(model.count(for: .video) == 1)
    }
}
