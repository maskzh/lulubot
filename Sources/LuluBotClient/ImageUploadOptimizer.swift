import Foundation
#if canImport(ImageIO) && canImport(UniformTypeIdentifiers)
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
#endif

/// 上传与分享图片的缩放压缩辅助（基于 ImageIO，零 UIKit/AppKit 依赖，供 iOS 主 App、Share Extension 与单元测试共用）：
/// - 小图与普通截图原样保留，不无谓降质
/// - 超限或超高分辨率实拍图按长边阶梯缩放并分档压缩为 JPEG，避免 HEIC 转 JPEG 反膨胀
public enum ImageUploadOptimizer {
    /// 单档缩放与 JPEG 压缩参数
    public struct Step: Equatable, Sendable {
        /// 缩放后的最大长边像素（不超过原图长边，不放大）
        public let maxLongEdge: Int
        /// JPEG 质量（0...1）
        public let quality: Double

        public init(maxLongEdge: Int, quality: Double) {
            self.maxLongEdge = maxLongEdge
            self.quality = quality
        }
    }

    /// 压缩策略
    public struct Policy: Equatable, Sendable {
        /// 目标体积上限（字节）
        public let maxBytes: Int
        /// 即使体积未超 maxBytes，原图长边超过该像素时也尝试轻量优化（nil 表示仅在超体积时压缩）
        public let triggerLongEdge: Int?
        /// 无法压进 maxBytes 时是否返回 nil（分享扩展受钥匙串上限约束为 true；相册发图可回退原图为 false）
        public let requireWithinMaxBytes: Bool
        /// 由高到低依次尝试的缩放与质量阶梯
        public let steps: [Step]

        public init(
            maxBytes: Int,
            triggerLongEdge: Int?,
            requireWithinMaxBytes: Bool,
            steps: [Step]
        ) {
            self.maxBytes = maxBytes
            self.triggerLongEdge = triggerLongEdge
            self.requireWithinMaxBytes = requireWithinMaxBytes
            self.steps = steps
        }

        /// 分享扩展策略：<= 2MB 原样保留；> 2MB 必须压到 <= 2MB，否则返回 nil
        public static let sharePolicy = Policy(
            maxBytes: ImageUploadOptimizer.defaultMaxBytes,
            triggerLongEdge: nil,
            requireWithinMaxBytes: true,
            steps: ImageUploadOptimizer.defaultSteps
        )

        /// 相册发图策略：普通小图/截图原样保留；> 2MB 或长边 > 3072px 实拍图缩放压缩且绝不反膨胀
        public static let photoPickerPolicy = Policy(
            maxBytes: ImageUploadOptimizer.defaultMaxBytes,
            triggerLongEdge: ImageUploadOptimizer.photoTriggerLongEdge,
            requireWithinMaxBytes: false,
            steps: ImageUploadOptimizer.defaultSteps
        )
    }

    /// 优化结果
    public struct Result: Equatable, Sendable {
        /// 最终待发送的图片字节
        public let data: Data
        /// 推荐文件扩展名（未重编码时保持原扩展名，重编码后为 `jpg`）
        public let fileExtension: String
        /// 是否经过缩放/重编码
        public let wasReencoded: Bool
    }

    /// 默认单图体积上限（2 MB，与分享钥匙串限制一致，也避免移动端大图 Base64 上传过慢）
    public static let defaultMaxBytes = 2 * 1024 * 1024
    /// 相册发图触发分辨率优化的长边阈值（3072px：高于各代 iPhone 截图高度 2868px，覆盖 12MP+ 实拍照片）
    public static let photoTriggerLongEdge = 3072
    /// 默认缩放与质量阶梯：优先保持 2048px 清晰度，超限时逐步收敛确保压进上限
    public static let defaultSteps: [Step] = [
        Step(maxLongEdge: 2048, quality: 0.82),
        Step(maxLongEdge: 2048, quality: 0.68),
        Step(maxLongEdge: 1600, quality: 0.68),
        Step(maxLongEdge: 1600, quality: 0.55),
        Step(maxLongEdge: 1280, quality: 0.55),
        Step(maxLongEdge: 1280, quality: 0.45),
    ]

    /// 读取本地图片并按策略优化
    public static func optimize(fileAt url: URL, policy: Policy) -> Result? {
        guard let raw = try? Data(contentsOf: url) else { return nil }
        return optimize(data: raw, originalExtension: url.pathExtension, policy: policy)
    }

    /// 按策略优化图片字节；不满足严格上限要求或无法解码时返回 nil
    public static func optimize(data raw: Data, originalExtension: String, policy: Policy) -> Result? {
        let fallbackExt = originalExtension.isEmpty ? "jpg" : originalExtension
        let withinMaxBytes = raw.count <= policy.maxBytes
        if withinMaxBytes, policy.triggerLongEdge == nil {
            return Result(data: raw, fileExtension: fallbackExt, wasReencoded: false)
        }

        #if canImport(ImageIO) && canImport(UniformTypeIdentifiers)
        guard let source = CGImageSourceCreateWithData(raw as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return (withinMaxBytes || !policy.requireWithinMaxBytes)
                ? Result(data: raw, fileExtension: fallbackExt, wasReencoded: false)
                : nil
        }

        let frameCount = CGImageSourceGetCount(source)
        let originalMaxEdge = readMaxLongEdge(from: source)

        // 体积已在上限内：动图或分辨率未超阈值时原样保留，避免无谓重编码
        if withinMaxBytes {
            guard frameCount == 1,
                  let triggerLongEdge = policy.triggerLongEdge,
                  let originalMaxEdge,
                  originalMaxEdge > triggerLongEdge else {
                return Result(data: raw, fileExtension: fallbackExt, wasReencoded: false)
            }
            // 仅用首档高质量尝试轻量减负；若未能变小则保留原图，绝不反膨胀或过度降质
            if let first = policy.steps.first,
               let image = makeThumbnail(from: source, maxPixelSize: min(originalMaxEdge, first.maxLongEdge)),
               let jpeg = encodeJPEG(image, quality: first.quality),
               jpeg.count < raw.count {
                return Result(data: jpeg, fileExtension: "jpg", wasReencoded: true)
            }
            return Result(data: raw, fileExtension: fallbackExt, wasReencoded: false)
        }

        // 体积超限：沿阶梯缩放 + 降质直到压进上限
        var cachedSize: Int?
        var cachedImage: CGImage?
        var smallestCandidate: Data?

        for step in policy.steps {
            let targetEdge = originalMaxEdge.map { min($0, step.maxLongEdge) } ?? step.maxLongEdge
            let image: CGImage
            if cachedSize == targetEdge, let existing = cachedImage {
                image = existing
            } else if let decoded = makeThumbnail(from: source, maxPixelSize: targetEdge) {
                cachedSize = targetEdge
                cachedImage = decoded
                image = decoded
            } else {
                continue
            }

            guard let jpeg = encodeJPEG(image, quality: step.quality) else { continue }
            if smallestCandidate == nil || jpeg.count < smallestCandidate!.count {
                smallestCandidate = jpeg
            }
            if jpeg.count <= policy.maxBytes {
                return Result(data: jpeg, fileExtension: "jpg", wasReencoded: true)
            }
        }

        if policy.requireWithinMaxBytes {
            return nil
        }
        if let smallest = smallestCandidate, smallest.count < raw.count {
            return Result(data: smallest, fileExtension: "jpg", wasReencoded: true)
        }
        return Result(data: raw, fileExtension: fallbackExt, wasReencoded: false)
        #else
        return (withinMaxBytes || !policy.requireWithinMaxBytes)
            ? Result(data: raw, fileExtension: fallbackExt, wasReencoded: false)
            : nil
        #endif
    }

    #if canImport(ImageIO) && canImport(UniformTypeIdentifiers)
    private static func readMaxLongEdge(from source: CGImageSource) -> Int? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else { return nil }
        return max(width, height)
    }

    private static func makeThumbnail(from source: CGImageSource, maxPixelSize: Int) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maxPixelSize),
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private static func encodeJPEG(_ image: CGImage, quality: Double) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else { return nil }
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality,
        ]
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }
    #endif
}
