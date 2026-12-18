import Foundation
import LuluBotCore
import LuluBotKit

/// 客户端本地输入框草稿持久化：按 server 地址分文件存放在 Application Support，App 重启或覆盖重装均保留（不做多端同步）
public struct DraftStore: Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        public var segments: [MessageSegment]
        public var attachments: MessageAttachments

        public init(segments: [MessageSegment], attachments: MessageAttachments = MessageAttachments()) {
            self.segments = segments
            self.attachments = attachments
        }

        public var isEmpty: Bool {
            segments.isEmpty && attachments.isEmpty
        }
    }

    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    /// 存放在 Application Support 而非 Caches，避免被系统按缓存清理，且重启或覆盖重装后仍保留
    public static let standard = DraftStore(
        directory: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LuluBot/drafts", isDirectory: true)
    )

    public func load(for endpoint: EngineEndpoint) -> [String: Entry] {
        guard let data = try? Data(contentsOf: url(for: endpoint)),
              let decoded = try? EngineProtocol.decode([String: Entry].self, from: data) else {
            return [:]
        }
        return decoded
    }

    public func save(_ entries: [String: Entry], for endpoint: EngineEndpoint) {
        let nonEmpty = entries.filter { !$0.value.isEmpty }
        let fileURL = url(for: endpoint)
        if nonEmpty.isEmpty {
            try? FileManager.default.removeItem(at: fileURL)
            return
        }
        guard let data = try? EngineProtocol.encode(nonEmpty) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: .atomic)
    }

    /// 删除指定服务器地址对应的本地草稿（移除服务器时调用）
    public func remove(for endpoint: EngineEndpoint) {
        try? FileManager.default.removeItem(at: fileURL(for: endpoint))
    }

    private func fileURL(for endpoint: EngineEndpoint) -> URL {
        url(for: endpoint)
    }

    private func url(for endpoint: EngineEndpoint) -> URL {
        directory.appendingPathComponent(endpoint.cacheKey + ".json")
    }
}
