import CoreGraphics
import Foundation
import ImageIO
import Observation
import Testing
import UniformTypeIdentifiers
@testable import LuluBotClient
@testable import LuluBotDesign

@MainActor
@Suite("制品封面加载：首帧缓存命中、不清空与延迟进度指示")
struct ArtifactCoverTests {
    /// 生成测试用纯色 PNG 文件
    private static func makeTempPNG(width: Int, height: Int) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("LuluBotArtifactCoverTests", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(UUID().uuidString).png")
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw NSError(domain: "ArtifactCoverTests", code: 1)
        }
        ctx.setFillColor(red: 0.4, green: 0.6, blue: 0.8, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let image = ctx.makeImage(),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw NSError(domain: "ArtifactCoverTests", code: 2)
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw NSError(domain: "ArtifactCoverTests", code: 3)
        }
        return url
    }

    @Test("初始化同步命中内存缓存，首帧直接显示已解码封面")
    func modelReadsMemoryCacheSynchronously() async throws {
        let url = try Self.makeTempPNG(width: 320, height: 180)
        defer {
            PreviewImageCache.shared.invalidate(url: url)
            try? FileManager.default.removeItem(at: url)
        }
        PreviewImageCache.shared.invalidate(url: url)
        let decoded = try #require(await PreviewImageCache.shared.loadImage(for: url, maxPixelSize: ArtifactCoverModel.maxPixelSize))
        let model = ArtifactCoverModel(localURL: url)
        #expect(model.image != nil)
        #expect(model.image?.width == decoded.width)
        #expect(model.image?.height == decoded.height)
        #expect(!model.didFail)
        #expect(!model.showsProgress)
    }

    @Test("重新加载时保留已有图片且不显示进度指示")
    func reloadKeepsDisplayedImage() async throws {
        let url = try Self.makeTempPNG(width: 320, height: 180)
        defer {
            PreviewImageCache.shared.invalidate(url: url)
            try? FileManager.default.removeItem(at: url)
        }
        PreviewImageCache.shared.invalidate(url: url)
        let decoded = try #require(await PreviewImageCache.shared.loadImage(for: url, maxPixelSize: ArtifactCoverModel.maxPixelSize))
        let model = ArtifactCoverModel(localURL: url)
        let task = Task {
            await model.load(localURL: url) {
                try? await Task.sleep(for: .milliseconds(250))
                return decoded
            }
        }
        try await Task.sleep(for: .milliseconds(200))
        #expect(model.image != nil)
        #expect(!model.showsProgress)
        await task.value
        #expect(model.image?.width == decoded.width)
        #expect(!model.showsProgress)
        #expect(!model.didFail)
    }

    @Test("慢加载延迟显示进度指示并在完成后收起，快加载不闪现进度指示")
    func slowLoadShowsDelayedProgressAndFastLoadDoesNot() async throws {
        let url = try Self.makeTempPNG(width: 240, height: 240)
        defer {
            PreviewImageCache.shared.invalidate(url: url)
            try? FileManager.default.removeItem(at: url)
        }
        PreviewImageCache.shared.invalidate(url: url)
        let decoded = try #require(PreviewImageCache.decodeCGImage(at: url, maxPixelSize: ArtifactCoverModel.maxPixelSize))
        let slowModel = ArtifactCoverModel(localURL: url)
        #expect(slowModel.image == nil)
        // 加载卡在闸门上，待观察到进度指示后再放行，不依赖固定时长（并行跑窗口类测试时主线程会被占用）
        final class Gate { var released = false }
        let gate = Gate()
        let startedAt = ContinuousClock.now
        let slowTask = Task {
            await slowModel.load(localURL: url) {
                while !gate.released { try? await Task.sleep(for: .milliseconds(10)) }
                return decoded
            }
        }
        await Task.yield()
        // 主线程被占用时检查可能已过宽限，仅在宽限内才断言尚未显示
        if ContinuousClock.now - startedAt < ArtifactCoverModel.progressDelay {
            #expect(!slowModel.showsProgress)
        }
        let deadline = ContinuousClock.now + .seconds(10)
        while !slowModel.showsProgress, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(slowModel.showsProgress)
        gate.released = true
        await slowTask.value
        #expect(!slowModel.showsProgress)
        #expect(slowModel.image != nil)
        #expect(!slowModel.didFail)

        let fastModel = ArtifactCoverModel(localURL: nil)
        var progressDuringFastLoad = false
        await fastModel.load(localURL: nil) {
            await Task.yield()
            progressDuringFastLoad = fastModel.showsProgress
            return decoded
        }
        #expect(!progressDuringFastLoad)
        #expect(!fastModel.showsProgress)
        #expect(fastModel.image != nil)
    }

    @Test("ArtifactModel 写入相同的服务器筛选不触发观察通知")
    func selectedServerIdDeduplicatesWrites() {
        let pool = ServerConnectionPool<ConversationModels>(
            clientKind: .mobile,
            cache: nil,
            chatFontSize: .mobile,
            showsReplyActions: false
        )
        defer { pool.stopAll() }
        let model = ArtifactModel<ConversationModels>(pool: pool)
        final class FlagBox: @unchecked Sendable {
            var triggered = false
        }
        let initialFlag = FlagBox()
        withObservationTracking {
            _ = model.selectedServerId
        } onChange: {
            initialFlag.triggered = true
        }
        model.selectedServerId = nil
        #expect(!initialFlag.triggered)

        model.selectedServerId = "srv"
        let sameFlag = FlagBox()
        withObservationTracking {
            _ = model.selectedServerId
        } onChange: {
            sameFlag.triggered = true
        }
        model.selectedServerId = "srv"
        #expect(!sameFlag.triggered)
    }
}
