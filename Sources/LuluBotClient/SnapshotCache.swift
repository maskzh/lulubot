import Foundation
import LuluBotKit

/// 本地缓存：镜像数据与事件位置一起按 server 地址存盘，冷启动先显示上次的数据，再按位置补发（Mac 与 iOS 共用）
public struct SnapshotCache: Sendable {
    /// 缓存格式版本；版本不一致的旧缓存只用于秒开，不按游标续传，连上后拉全量快照补齐新增字段
    public static let currentSchemaVersion = 3

    public struct Entry: Codable, Sendable {
        public var snapshot: EngineSnapshot
        /// 与 snapshot 同一时刻的事件位置，连上后从这里补发
        public var cursor: EventCursor
        /// 写入缓存时的格式版本（旧版缓存没有该字段，解码为 0）
        public var schemaVersion: Int

        public init(snapshot: EngineSnapshot, cursor: EventCursor, schemaVersion: Int = SnapshotCache.currentSchemaVersion) {
            self.snapshot = snapshot
            self.cursor = cursor
            self.schemaVersion = schemaVersion
        }

        private enum CodingKeys: String, CodingKey {
            case snapshot
            case cursor
            case schemaVersion
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            snapshot = try c.decode(EngineSnapshot.self, forKey: .snapshot)
            cursor = try c.decode(EventCursor.self, forKey: .cursor)
            schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 0
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(snapshot, forKey: .snapshot)
            try c.encode(cursor, forKey: .cursor)
            try c.encode(schemaVersion, forKey: .schemaVersion)
        }
    }

    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    /// 默认放在系统缓存目录（空间不足时可被系统清理，丢了只是冷启动多拉一次）
    public static let standard = SnapshotCache(
        directory: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LuluBot/snapshots", isDirectory: true)
    )

    public func load(for endpoint: EngineEndpoint) -> Entry? {
        guard let data = try? Data(contentsOf: url(for: endpoint)) else { return nil }
        return try? EngineProtocol.decode(Entry.self, from: data)
    }

    public func save(_ entry: Entry, for endpoint: EngineEndpoint) {
        guard let data = try? EngineProtocol.encode(entry) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: url(for: endpoint), options: .atomic)
    }

    /// 删除指定服务器地址对应的本地缓存（移除服务器时调用）
    public func remove(for endpoint: EngineEndpoint) {
        try? FileManager.default.removeItem(at: url(for: endpoint))
    }

    /// 每个 server 地址一个文件
    private func url(for endpoint: EngineEndpoint) -> URL {
        directory.appendingPathComponent(endpoint.cacheKey + ".json")
    }
}

extension EngineEndpoint {
    /// 本地缓存（数据快照、远程文件）按 server 地址区分用的名字：地址里的符号换成下划线
    var cacheKey: String {
        String(String(describing: self).map { $0.isLetter || $0.isNumber ? $0 : "_" })
    }
}
