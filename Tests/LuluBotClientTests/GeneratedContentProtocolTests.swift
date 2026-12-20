import Foundation
import Testing
import LuluBotCore
@testable import LuluBotKit
@testable import LuluBotClient

@Suite("生成内容统一协议模型（generatedContents / deleteGeneratedContent）")
struct GeneratedContentProtocolTests {
    @Test("GeneratedContentMeta 兼容旧 meta 缺省 kind=web，未知 kind 原样解码不失败")
    func generatedContentMetaDecodeCompat() throws {
        let legacy = Data(#"{"id":"old","title":"旧网页","currentVersion":1,"versions":[{"version":1,"createdAt":"2026-12-01T08:00:00Z","entryFile":"index.html","fileCount":1,"totalBytes":10}],"createdAt":"2026-12-01T08:00:00Z","updatedAt":"2026-12-01T08:00:00Z"}"#.utf8)
        let meta = try EngineProtocol.decode(GeneratedContentMeta.self, from: legacy)
        #expect(meta.kind == GeneratedContentKind.web)
        #expect(meta.currentVersion == 1)

        let unknown = Data(#"{"id":"model","kind":"model-3d","title":"模型","currentVersion":1,"versions":[{"version":1,"createdAt":"2026-12-01T08:00:00Z","entryFile":"content.glb","fileCount":1,"totalBytes":3,"mimeType":"model/gltf-binary"}],"createdAt":"2026-12-01T08:00:00Z","updatedAt":"2026-12-01T08:00:00Z"}"#.utf8)
        let unknownMeta = try EngineProtocol.decode(GeneratedContentMeta.self, from: unknown)
        #expect(unknownMeta.kind == "model-3d")
        #expect(unknownMeta.currentVersionInfo?.mimeType == "model/gltf-binary")
        let ref = try #require(unknownMeta.fileReference())
        #expect(ref.httpPath == "/generated-content/model/v1/content.glb")
    }

    @Test("快照与事件以 generatedContents 为唯一正式字段，旧 artifacts 字段/事件在边界兼容解码")
    func snapshotAndEventPreferGeneratedContents() throws {
        let meta = GeneratedContentMeta(
            id: "img-1", kind: GeneratedContentKind.image, title: "猫", currentVersion: 1,
            versions: [GeneratedContentVersion(version: 1, entryFile: "content.png", fileCount: 1, totalBytes: 3)],
            createdAt: Date(timeIntervalSince1970: 1_797_327_601),
            updatedAt: Date(timeIntervalSince1970: 1_797_327_601)
        )
        let snapshot = EngineSnapshot(
            bots: [], agents: [], groups: [], tasks: [], surfaces: [], schedules: [],
            botStatuses: [:], sessionTitles: [:], botActivities: [:], subagentsByBot: [:],
            scheduleSessionStatuses: [:], imStatuses: [:], serverSettings: ServerSettings(),
            sharedSkills: [], generatedContents: [meta]
        )
        let encoded = try EngineProtocol.encode(snapshot)
        let object = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(object["generatedContents"] != nil)
        #expect(object["artifacts"] == nil)
        let decoded = try EngineProtocol.decode(EngineSnapshot.self, from: encoded)
        #expect(decoded.generatedContents?.map(\.id) == ["img-1"])

        // 旧快照 artifacts 字段在边界解码到 generatedContents
        let legacySnap = Data(#"{"artifacts":[{"id":"old","title":"旧","currentVersion":1,"versions":[],"createdAt":"2026-12-01T08:00:00Z","updatedAt":"2026-12-01T08:00:00Z"}]}"#.utf8)
        let legacyDecoded = try EngineProtocol.decode(EngineSnapshot.self, from: legacySnap)
        #expect(legacyDecoded.generatedContents?.first?.id == "old")
        #expect(legacyDecoded.generatedContents?.first?.kind == GeneratedContentKind.web)

        // generatedContents 事件编码为 generatedContents；旧 artifacts 事件名在边界解码到 .generatedContents
        let event = EngineEvent.generatedContents([meta])
        let eventJSON = String(decoding: try EngineProtocol.encode(event), as: UTF8.self)
        #expect(eventJSON.contains(#""event":"generatedContents""#))
        #expect(eventJSON.contains(#""generatedContents":["#))
        let legacyEvent = Data(#"{"event":"artifacts","seq":1,"data":{"artifacts":[{"id":"old","title":"旧","currentVersion":1,"versions":[],"createdAt":"2026-12-01T08:00:00Z","updatedAt":"2026-12-01T08:00:00Z"}]}}"#.utf8)
        let inbound = try EngineProtocol.decodeServerFrame(from: legacyEvent)
        guard case .frame(.event(.generatedContents(let list), seq: 1)) = inbound else {
            Issue.record("旧 artifacts 事件应解码为 generatedContents")
            return
        }
        #expect(list.first?.kind == GeneratedContentKind.web)
    }

    @Test("deleteGeneratedContent 请求编码为唯一正式方法名，旧 deleteArtifact 仅保留解码/编码兼容")
    func deleteGeneratedContentRequestGolden() throws {
        let request = ClientFrame(id: 9, request: .deleteGeneratedContent(id: "img-abc"))
        let json = String(decoding: try EngineProtocol.encode(request), as: UTF8.self)
        #expect(json == #"{"id":9,"method":"deleteGeneratedContent","params":{"id":"img-abc"}}"#)
        let decoded = try EngineProtocol.decode(ClientFrame.self, from: Data(json.utf8))
        guard case .deleteGeneratedContent(let id) = decoded.request else {
            Issue.record("应解码为 deleteGeneratedContent")
            return
        }
        #expect(id == "img-abc")

        let legacyRequest = try EngineProtocol.decode(ClientFrame.self, from: Data(#"{"id":10,"method":"deleteArtifact","params":{"id":"old"}}"#.utf8))
        guard case .deleteArtifact(let legacyID) = legacyRequest.request else {
            Issue.record("旧 deleteArtifact 方法应兼容解码")
            return
        }
        #expect(legacyID == "old")
    }

    @Test("网页引用使用 /generated-content/ 前缀并兼容旧 /a/ 链接解析")
    func generatedContentReferencePrefixes() throws {
        let ref = ArtifactReference(id: "calc", version: 2)
        #expect(ref.httpPath == "/generated-content/calc/v2/")
        #expect(ArtifactReference.parse(URL(string: "http://host/generated-content/calc/v2/")!) == ref)
        #expect(ArtifactReference.parse(URL(string: "http://host/a/calc/v2/")!) == ref)
        #expect(ArtifactReference.parse(URL(string: "artifact://calc/v2")!) == ref)
    }

    @Test("卡片时间副标题按今天/昨天/同年/跨年格式化")
    func shortStampFormatting() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 20, hour: 15, minute: 30)))
        let today = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 20, hour: 9, minute: 5)))
        let yesterday = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 19, hour: 21, minute: 8)))
        let sameYear = try #require(calendar.date(from: DateComponents(year: 2026, month: 3, day: 2, hour: 7, minute: 4)))
        let lastYear = try #require(calendar.date(from: DateComponents(year: 2025, month: 3, day: 2, hour: 7, minute: 4)))
        #expect(GeneratedContentTimeFormat.shortStamp(today, now: now, calendar: calendar).hasSuffix("09:05"))
        #expect(GeneratedContentTimeFormat.shortStamp(yesterday, now: now, calendar: calendar).hasSuffix("21:08"))
        #expect(GeneratedContentTimeFormat.shortStamp(sameYear, now: now, calendar: calendar) == "03-02 07:04")
        #expect(GeneratedContentTimeFormat.shortStamp(lastYear, now: now, calendar: calendar) == "2025-03-02")
    }
}
