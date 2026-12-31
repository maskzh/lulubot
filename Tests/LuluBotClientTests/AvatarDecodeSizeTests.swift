import Foundation
@testable import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI
import Testing

@MainActor
@Suite("头像按显示尺寸解码且渲染路径不读盘")
struct AvatarDecodeSizeTests {
    @Test("BotAvatar 按直径 × 屏幕倍率请求解码像素，而不是固定大缩略图")
    func avatarRequestsDisplayPixelSize() {
        let original = BotAvatarImages.loadForFiles
        defer { BotAvatarImages.loadForFiles = original }
        var requested: [Int] = []
        BotAvatarImages.loadForFiles = { _, _, maxPixelSize in
            requested.append(maxPixelSize)
            return nil
        }
        let bot = Bot(id: "img", name: "图片", agentId: "codex", workspacePath: "/tmp/img", avatar: "/avatars/img.png")
        let renderer = ImageRenderer(content: BotAvatar(bot: bot, size: 48).environment(\.displayScale, 3))
        _ = renderer.cgImage
        #expect(requested.first == 144)
    }

    @Test("远程模式缓存位置是纯路径换算：文件未下载也能拿到，与下载后 cached 的结果一致")
    func cacheLocationIsPurePathMapping() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = RemoteFiles(cacheRootOverride: root, forceRemote: true)
        let path = "/avatars/a.png"
        let location = files.cacheLocation(for: path)
        #expect(location == root.appendingPathComponent(path).path)
        #expect(files.cached(path) == nil)

        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: location).deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data([0]).write(to: URL(fileURLWithPath: location))
        #expect(files.cached(path) == location)
    }

    @Test("本机模式缓存位置即原路径")
    func cacheLocationLocalMode() {
        #expect(RemoteFiles().cacheLocation(for: "/tmp/x.png") == "/tmp/x.png")
    }
}
