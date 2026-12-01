import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import LuluBotCore

@Suite("图片尺寸预留")
struct ImagePixelSizeTests {
    /// 在临时目录写一张指定像素尺寸与 EXIF 方向的 JPEG
    private func writeImage(width: Int, height: Int, orientation: Int = 1) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pixel-size-\(UUID().uuidString).jpg")
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        let image = try #require(context.makeImage())
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, [kCGImagePropertyOrientation: orientation] as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))
        return url
    }

    @Test("EXIF 方向 5~8 旋转 90°，宽高互换")
    func orientationSwapsAxes() {
        #expect(ImagePixelSize.oriented(width: 1600, height: 1000, orientation: 1) == CGSize(width: 1600, height: 1000))
        #expect(ImagePixelSize.oriented(width: 1600, height: 1000, orientation: 3) == CGSize(width: 1600, height: 1000))
        #expect(ImagePixelSize.oriented(width: 1600, height: 1000, orientation: 6) == CGSize(width: 1000, height: 1600))
        #expect(ImagePixelSize.oriented(width: 1600, height: 1000, orientation: 8) == CGSize(width: 1000, height: 1600))
        #expect(ImagePixelSize.oriented(width: 0, height: 1000, orientation: 1) == nil)
    }

    @Test("只读文件头取得显示尺寸（含方向）")
    func readsDisplaySizeFromHeader() throws {
        let plain = try writeImage(width: 64, height: 40)
        let rotated = try writeImage(width: 64, height: 40, orientation: 6)
        defer { try? FileManager.default.removeItem(at: plain); try? FileManager.default.removeItem(at: rotated) }
        #expect(ImagePixelSize.read(at: plain) == CGSize(width: 64, height: 40))
        #expect(ImagePixelSize.read(at: rotated) == CGSize(width: 40, height: 64))
    }

    @Test("非图片、不存在的文件与远程地址返回 nil")
    func nonImagesReturnNil() throws {
        let text = FileManager.default.temporaryDirectory.appendingPathComponent("pixel-size-\(UUID().uuidString).txt")
        try "hello".write(to: text, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: text) }
        #expect(ImagePixelSize.read(at: text) == nil)
        #expect(ImagePixelSize.read(at: URL(fileURLWithPath: "/nonexistent/\(UUID().uuidString).png")) == nil)
        #expect(ImagePixelSize.read(at: URL(string: "https://example.com/a.png")!) == nil)
    }

    @Test("收集正文内的本地图片（含引用与列表嵌套），忽略远程图片")
    func collectsLocalImageURLs() {
        let markdown = """
        ![顶层](/tmp/a.png)

        > ![引用内](/tmp/b.png)

        - 列表项

          ![列表内](/tmp/c.png)

        ![远程](https://example.com/d.png)
        """
        #expect(ImagePixelSize.localImageURLs(in: markdown).map(\.path) == ["/tmp/a.png", "/tmp/b.png", "/tmp/c.png"])
    }
}
