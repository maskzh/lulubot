import AppKit
import SwiftUI

/// 鹿鹿的默认头像：极简小鹿脸（图形定义见 FawnFacePainter），由外层裁成圆形
struct FawnFaceAvatar: View {
    var body: some View {
        Canvas { context, size in
            context.withCGContext { ctx in
                FawnFacePainter.drawFace(in: ctx, rect: CGRect(origin: .zero, size: size))
            }
        }
        .aspectRatio(1, contentMode: .fit)
    }

    /// 头像图片边长（像素）
    private static let renderSize: CGFloat = 512

    /// 渲染成 PNG 数据，写入头像目录作为普通图片头像
    @MainActor
    static func pngData() -> Data? {
        let renderer = ImageRenderer(content: FawnFaceAvatar().frame(width: renderSize, height: renderSize))
        guard let cgImage = renderer.cgImage else { return nil }
        return NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:])
    }
}
