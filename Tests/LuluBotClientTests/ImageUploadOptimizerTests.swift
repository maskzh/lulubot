import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import LuluBotClient

@Suite("上传与分享图片缩放压缩")
struct ImageUploadOptimizerTests {
    /// 生成确定性高熵 RGB 位图（模拟实拍细节，使 HEIC/JPG 体积超过 2MB）
    private static func makeNoisyImage(width: Int, height: Int) throws -> CGImage {
        let bytesPerPixel = 4
        var pixels = [UInt8](repeating: 255, count: width * height * bytesPerPixel)
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        for y in 0..<height {
            for x in 0..<width {
                // 混合高频噪点与局部纹理，既高熵又有空间相关性
                state = state &* 6364136223846793005 &+ 1442695040888963407
                let noise = UInt8(truncatingIfNeeded: state >> 56)
                let offset = (y * width + x) * bytesPerPixel
                pixels[offset] = noise ^ UInt8(truncatingIfNeeded: x &* 3)
                pixels[offset + 1] = UInt8(truncatingIfNeeded: (state >> 48)) ^ UInt8(truncatingIfNeeded: y &* 5)
                pixels[offset + 2] = UInt8(truncatingIfNeeded: (state >> 40)) ^ UInt8(truncatingIfNeeded: (x ^ y))
                pixels[offset + 3] = 255
            }
        }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        let data = Data(pixels)
        let provider = try #require(CGDataProvider(data: data as CFData))
        return try #require(CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * bytesPerPixel,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))
    }

    private static func encode(_ image: CGImage, type: UTType, quality: Double = 0.9) throws -> Data {
        let out = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))
        return out as Data
    }

    private static func pixelLongEdge(of data: Data) -> Int? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return max(w, h)
    }

    @Test("小图与常见 iPhone 截图在两种策略下均原样保留，不无谓重编码")
    func smallScreenshotPreservedVerbatim() throws {
        // 模拟 1206×2622 截图（纯色渐变，PNG 体积远小于 2MB 且长边 <= 3072）
        let width = 1206
        let height = 2622
        var pixels = [UInt8](repeating: 240, count: width * height * 4)
        for y in 0..<height {
            let shade = UInt8(y * 255 / height)
            for x in 0..<width {
                let offset = (y * width + x) * 4
                pixels[offset] = shade
                pixels[offset + 1] = 220
                pixels[offset + 2] = 200
                pixels[offset + 3] = 255
            }
        }
        let provider = try #require(CGDataProvider(data: Data(pixels) as CFData))
        let image = try #require(CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))
        let png = try Self.encode(image, type: .png)
        #expect(png.count < ImageUploadOptimizer.defaultMaxBytes)

        let shareResult = try #require(ImageUploadOptimizer.optimize(data: png, originalExtension: "png", policy: .sharePolicy))
        #expect(!shareResult.wasReencoded)
        #expect(shareResult.fileExtension == "png")
        #expect(shareResult.data == png)

        let pickerResult = try #require(ImageUploadOptimizer.optimize(data: png, originalExtension: "png", policy: .photoPickerPolicy))
        #expect(!pickerResult.wasReencoded)
        #expect(pickerResult.fileExtension == "png")
        #expect(pickerResult.data == png)
    }

    @Test("超 2MB 的高分辨率 HEIC 缩放压缩后稳定压进 2MB 且绝不反膨胀")
    func largeHEICCompressesWithinLimitWithoutInflation() throws {
        // 4032×3024（12MP）高熵图像编为 HEIC，使其原文件大于 2MB
        let image = try Self.makeNoisyImage(width: 4032, height: 3024)
        let heic = try Self.encode(image, type: .heic, quality: 0.72)
        #expect(heic.count > ImageUploadOptimizer.defaultMaxBytes)

        let shareResult = try #require(ImageUploadOptimizer.optimize(data: heic, originalExtension: "heic", policy: .sharePolicy))
        #expect(shareResult.wasReencoded)
        #expect(shareResult.fileExtension == "jpg")
        #expect(shareResult.data.count <= ImageUploadOptimizer.defaultMaxBytes)
        #expect(shareResult.data.count < heic.count)
        #expect((Self.pixelLongEdge(of: shareResult.data) ?? Int.max) <= 2048)

        let pickerResult = try #require(ImageUploadOptimizer.optimize(data: heic, originalExtension: "heic", policy: .photoPickerPolicy))
        #expect(pickerResult.wasReencoded)
        #expect(pickerResult.fileExtension == "jpg")
        #expect(pickerResult.data.count <= ImageUploadOptimizer.defaultMaxBytes)
        #expect(pickerResult.data.count < heic.count)
    }

    @Test("超 2MB 的高分辨率 JPEG 稳定压缩进 2MB")
    func largeJPEGCompressesWithinLimit() throws {
        let image = try Self.makeNoisyImage(width: 3024, height: 2268)
        let jpg = try Self.encode(image, type: .jpeg, quality: 0.92)
        #expect(jpg.count > ImageUploadOptimizer.defaultMaxBytes)

        let result = try #require(ImageUploadOptimizer.optimize(data: jpg, originalExtension: "jpg", policy: .sharePolicy))
        #expect(result.wasReencoded)
        #expect(result.fileExtension == "jpg")
        #expect(result.data.count <= ImageUploadOptimizer.defaultMaxBytes)
        #expect(result.data.count < jpg.count)
    }

    @Test("相册发图遇到 <= 2MB 但超 3072px 的大图时绝不反膨胀")
    func highResUnderLimitNeverInflates() throws {
        // 3600×2400 干净渐变图：HEIC 极小，转 JPEG 不可能更小时必须保留原图
        let width = 3600
        let height = 2400
        let pixels = [UInt8](repeating: 180, count: width * height * 4)
        let provider = try #require(CGDataProvider(data: Data(pixels) as CFData))
        let image = try #require(CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))
        let heic = try Self.encode(image, type: .heic, quality: 0.5)
        #expect(heic.count < ImageUploadOptimizer.defaultMaxBytes)

        let result = try #require(ImageUploadOptimizer.optimize(data: heic, originalExtension: "heic", policy: .photoPickerPolicy))
        #expect(result.data.count <= heic.count)
    }

    @Test("分享策略遇到无法压进上限或非图片超限数据时返回 nil，相册策略安全回退原数据")
    func strictVsFallbackPolicyBehavior() throws {
        let invalidBig = Data(repeating: 0xAB, count: ImageUploadOptimizer.defaultMaxBytes + 1024)
        #expect(ImageUploadOptimizer.optimize(data: invalidBig, originalExtension: "heic", policy: .sharePolicy) == nil)

        let fallback = try #require(ImageUploadOptimizer.optimize(data: invalidBig, originalExtension: "heic", policy: .photoPickerPolicy))
        #expect(!fallback.wasReencoded)
        #expect(fallback.fileExtension == "heic")
        #expect(fallback.data == invalidBig)
    }
}
