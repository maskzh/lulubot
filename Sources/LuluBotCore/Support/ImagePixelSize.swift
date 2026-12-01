import CoreGraphics
import Foundation
import ImageIO

/// 图片显示尺寸（只读文件头不解码）：对话里的图片在加载前按宽高比占位，LazyVStack 行高不随加载变化
public enum ImagePixelSize {
    /// EXIF 方向换算：5~8 为旋转 90°，宽高互换
    public static func oriented(width: Int, height: Int, orientation: Int) -> CGSize? {
        guard width > 0, height > 0 else { return nil }
        return (5...8).contains(orientation)
            ? CGSize(width: height, height: width)
            : CGSize(width: width, height: height)
    }

    /// 本地图片的显示尺寸；非本地文件、不存在或不是图片时返回 nil
    public static func read(at url: URL) -> CGSize? {
        guard url.isFileURL,
              let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return oriented(width: width, height: height, orientation: properties[kCGImagePropertyOrientation] as? Int ?? 1)
    }

    /// Markdown 正文里的本地图片地址（含引用与列表内嵌套）
    public static func localImageURLs(in markdown: String) -> [URL] {
        func collect(_ blocks: [MarkdownBlock]) -> [URL] {
            blocks.flatMap { block -> [URL] in
                switch block {
                case .image(_, let url): return url.isFileURL ? [url] : []
                case .blockQuote(let children): return collect(children)
                case .list(_, _, let items): return items.flatMap { collect($0.blocks) }
                default: return []
                }
            }
        }
        return collect(MarkdownDocument.parse(markdown))
    }
}
