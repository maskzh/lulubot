import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 缓存本地头像图片，避免视图刷新时反复读盘解码
@MainActor
enum AvatarImageCache {
    private static var cache: [String: NSImage] = [:]

    static func image(at path: String, remoteFiles: RemoteFiles) -> NSImage? {
        // 远程时后台下载头像；缓存按所属连接解析出的本机路径作键，避免不同服务器同路径头像串图
        guard let local = remoteFiles.cached(path) else {
            Task { await remoteFiles.fetch(URL(fileURLWithPath: path)) }
            return nil
        }
        if let cached = cache[local] { return cached }
        guard let loaded = NSImage(contentsOfFile: local) else { return nil }
        cache[local] = loaded
        return loaded
    }
}



