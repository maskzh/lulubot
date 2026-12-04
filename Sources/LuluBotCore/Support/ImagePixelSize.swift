import Foundation
#if canImport(ImageIO)
import ImageIO
#endif

/// 图片显示尺寸（只读文件头不解码）：对话里的图片在加载前按精确显示尺寸占位，行高不随加载变化
public enum ImagePixelSize {
    /// 默认 Retina 缩放倍率（用于把像素尺寸换算为逻辑点尺寸，避免小图被无谓放大）
    public static let defaultBackingScale: CGFloat = 2

    /// EXIF 方向换算：5~8 为旋转 90°，宽高互换
    public static func oriented(width: Int, height: Int, orientation: Int) -> CGSize? {
        guard width > 0, height > 0 else { return nil }
        return (5...8).contains(orientation)
            ? CGSize(width: height, height: width)
            : CGSize(width: width, height: height)
    }

    /// 根据图片像素尺寸与显示上限计算唯一确定的渲染尺寸（小图不放大，大图等比收敛到 maxWidth × maxHeight 内）
    public static func fitSize(
        pixelSize: CGSize,
        maxWidth: CGFloat,
        maxHeight: CGFloat,
        backingScale: CGFloat = defaultBackingScale
    ) -> CGSize {
        guard pixelSize.width > 0, pixelSize.height > 0, maxWidth > 0, maxHeight > 0 else {
            return CGSize(width: max(1, maxWidth), height: max(1, maxHeight))
        }
        let scaleDivisor = max(1, backingScale)
        let naturalWidth = pixelSize.width / scaleDivisor
        let naturalHeight = pixelSize.height / scaleDivisor
        let scale = min(1, min(maxWidth / naturalWidth, maxHeight / naturalHeight))
        return CGSize(
            width: max(1, (naturalWidth * scale).rounded()),
            height: max(1, (naturalHeight * scale).rounded())
        )
    }

    /// 本地图片的显示尺寸；非本地文件、不存在或不是图片时返回 nil
    public static func read(at url: URL) -> CGSize? {
        #if canImport(ImageIO)
        guard url.isFileURL,
              let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return oriented(width: width, height: height, orientation: properties[kCGImagePropertyOrientation] as? Int ?? 1)
        #else
        return nil
        #endif
    }

    #if canImport(Darwin)
    /// Markdown 正文里的本地图片地址（含引用与列表内嵌套）
    public static func localImageURLs(in markdown: String) -> [URL] {
        localImageURLs(in: MarkdownDocument.parse(markdown))
    }

    /// 从已解析的 Markdown 块中提取本地图片地址（避免重复解析）
    public static func localImageURLs(in blocks: [MarkdownBlock]) -> [URL] {
        blocks.flatMap { block -> [URL] in
            switch block {
            case .image(_, let url): return url.isFileURL ? [url] : []
            case .blockQuote(let children): return localImageURLs(in: children)
            case .list(_, _, let items): return items.flatMap { localImageURLs(in: $0.blocks) }
            default: return []
            }
        }
    }
    #endif
}
