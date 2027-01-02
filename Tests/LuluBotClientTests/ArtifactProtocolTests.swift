import Foundation
import Testing
import LuluBotCore
@testable import LuluBotKit
@testable import LuluBotClient

@Suite("制品统一协议模型（artifacts / deleteArtifact / Protocol v16）")
struct ArtifactProtocolTests {
    @Test("ArtifactMeta 要求 kind 必填，未知 kind 原样解码不失败")
    func artifactMetaDecode() throws {
        let missingKind = Data(#"{"id":"old","title":"旧网页","currentVersion":1,"versions":[{"version":1,"createdAt":"2026-12-01T08:00:00Z","entryFile":"index.html","fileCount":1,"totalBytes":10}],"createdAt":"2026-12-01T08:00:00Z","updatedAt":"2026-12-01T08:00:00Z"}"#.utf8)
        #expect(throws: (any Error).self) {
            _ = try EngineProtocol.decode(ArtifactMeta.self, from: missingKind)
        }

        let unknown = Data(#"{"id":"model","kind":"model-3d","title":"模型","currentVersion":1,"versions":[{"version":1,"createdAt":"2026-12-01T08:00:00Z","entryFile":"content.glb","fileCount":1,"totalBytes":3,"mimeType":"model/gltf-binary"}],"createdAt":"2026-12-01T08:00:00Z","updatedAt":"2026-12-01T08:00:00Z"}"#.utf8)
        let unknownMeta = try EngineProtocol.decode(ArtifactMeta.self, from: unknown)
        #expect(unknownMeta.kind == "model-3d")
        #expect(unknownMeta.currentVersionInfo?.mimeType == "model/gltf-binary")
        let ref = try #require(unknownMeta.fileReference())
        #expect(ref.httpPath == "/artifacts/model/v1/content.glb")
    }

    @Test("快照与事件以 artifacts 为唯一正式字段，deleteArtifact 为唯一删除方法")
    func snapshotAndEventUseArtifacts() throws {
        let meta = ArtifactMeta(
            id: "img-1", kind: ArtifactKind.image, title: "猫", currentVersion: 1,
            versions: [ArtifactVersion(version: 1, entryFile: "content.png", fileCount: 1, totalBytes: 3)],
            createdAt: Date(timeIntervalSince1970: 1_797_327_601),
            updatedAt: Date(timeIntervalSince1970: 1_797_327_601)
        )
        let snapshot = EngineSnapshot(
            bots: [], agents: [], threads: [], tasks: [], surfaces: [], schedules: [],
            threadStatuses: [:], sessionTitles: [:], threadActivities: [:], subagentsByThread: [:],
            imStatuses: [:], serverSettings: ServerSettings(),
            sharedSkills: [], artifacts: [meta]
        )
        let encoded = try EngineProtocol.encode(snapshot)
        let object = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(object["artifacts"] != nil)
        let decoded = try EngineProtocol.decode(EngineSnapshot.self, from: encoded)
        #expect(decoded.artifacts?.map(\.id) == ["img-1"])

        let event = EngineEvent.artifacts([meta])
        let eventJSON = String(decoding: try EngineProtocol.encode(event), as: UTF8.self)
        #expect(eventJSON.contains(#""event":"artifacts""#))
        #expect(eventJSON.contains(#""artifacts":["#))
        let inbound = try EngineProtocol.decodeServerFrame(from: Data(#"{"event":"artifacts","seq":1,"data":{"artifacts":[{"id":"img-1","kind":"image","title":"猫","currentVersion":1,"versions":[],"createdAt":"2026-12-01T08:00:00Z","updatedAt":"2026-12-01T08:00:00Z"}]}}"#.utf8))
        guard case .frame(.event(let decodedEvent, _)) = inbound, case .artifacts(let list) = decodedEvent else {
            Issue.record("artifacts 事件应可解码：\(inbound)")
            return
        }
        #expect(list.map(\.id) == ["img-1"])

        let request = ClientFrame(id: 9, request: .deleteArtifact(id: "img-abc"))
        let json = String(decoding: try EngineProtocol.encode(request), as: UTF8.self)
        #expect(json == #"{"id":9,"method":"deleteArtifact","params":{"id":"img-abc"}}"#)
        let decodedRequest = try EngineProtocol.decode(ClientFrame.self, from: Data(json.utf8))
        guard case .deleteArtifact(let id) = decodedRequest.request else {
            Issue.record("应解码为 deleteArtifact")
            return
        }
        #expect(id == "img-abc")
        #expect(EngineProtocol.version == 16)
    }

    @Test("uploadArtifactCoverIfNeeded 按 (id, version) 去重，失败吞错不弹 toast")
    @MainActor
    func uploadArtifactCoverDedupAndSwallowFailure() async throws {
        let session = EngineSession(
            client: EngineClient(endpoint: .unix(path: "/tmp/lulubot-cover-\(UUID().uuidString).sock"), kind: .mobile)
        )
        var requests: [EngineRequest] = []
        session.requestInterceptor = { request in
            requests.append(request)
            throw EngineClient.ClientError.failure("old server")
        }
        let data = Data([0xFF, 0xD8, 0xFF, 0xE0])
        session.uploadArtifactCoverIfNeeded(id: "web-1", version: 1, data: data)
        session.uploadArtifactCoverIfNeeded(id: "web-1", version: 1, data: data)
        session.uploadArtifactCoverIfNeeded(id: "web-1", version: 2, data: data)
        try await Task.sleep(for: .milliseconds(80))
        #expect(requests.count == 2)
        guard case .saveArtifactCover(let id, let version, let payload)? = requests.first else {
            Issue.record("应发送 saveArtifactCover")
            return
        }
        #expect(id == "web-1")
        #expect(version == 1)
        #expect(payload == data)
        #expect(session.toast == nil)
    }

    @Test("ArtifactVersion 缺失 hasCover 时默认 false，存在时正常解码；saveArtifactCover 线格式可往返")
    func artifactVersionHasCoverAndSaveCoverWire() throws {
        let legacy = Data(#"{"version":1,"createdAt":"2026-12-01T08:00:00Z","entryFile":"index.html","fileCount":1,"totalBytes":10}"#.utf8)
        let legacyVersion = try EngineProtocol.decode(ArtifactVersion.self, from: legacy)
        #expect(legacyVersion.hasCover == false)

        let withCover = Data(#"{"version":1,"createdAt":"2026-12-01T08:00:00Z","entryFile":"index.html","fileCount":1,"totalBytes":10,"hasCover":true}"#.utf8)
        #expect(try EngineProtocol.decode(ArtifactVersion.self, from: withCover).hasCover == true)

        let coverData = Data([0xFF, 0xD8, 0xFF, 0xE0])
        let frame = ClientFrame(id: 12, request: .saveArtifactCover(id: "web-1", version: 2, data: coverData))
        let encoded = try EngineProtocol.encode(frame)
        let object = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(object["method"] as? String == "saveArtifactCover")
        let params = try #require(object["params"] as? [String: Any])
        #expect(params["id"] as? String == "web-1")
        #expect(params["version"] as? Int == 2)
        #expect(params["data"] as? String == coverData.base64EncodedString())

        let decoded = try EngineProtocol.decode(ClientFrame.self, from: encoded)
        guard case .saveArtifactCover(let id, let version, let data) = decoded.request else {
            Issue.record("应解码为 saveArtifactCover")
            return
        }
        #expect(id == "web-1")
        #expect(version == 2)
        #expect(data == coverData)
    }

    @Test("制品引用使用 /artifacts/ 前缀；parse 只认 artifact:// 与 /artifacts/")
    func artifactReferencePrefixes() throws {
        let ref = ArtifactReference(id: "calc", version: 2)
        #expect(ref.httpPath == "/artifacts/calc/v2/")
        #expect(ArtifactReference.parse(URL(string: "http://host/artifacts/calc/v2/")!) == ref)
        #expect(ArtifactReference.parse(URL(string: "http://host/other/calc/v2/")!) == nil)
        #expect(ArtifactReference.parse(URL(string: "artifact://calc/v2")!) == ref)
        #expect(ArtifactReference.parse(URL(fileURLWithPath: "/tmp/calc.png")) == nil)
    }

    @Test("extractLinks 排除 ![alt](artifact://id) 图片语法，且 artifact 图片尺寸键使用 canonicalURLString")
    func extractLinksExcludesImageSyntax() throws {
        let markdown = """
        ![封面](artifact://img-1)
        [视频](artifact://vid-1)
        ![视频](artifact://vid-1)
        [![内嵌](artifact://img-1)](https://example.com)
        """
        let links = ArtifactReference.extractLinks(from: markdown)
        #expect(links.map(\.reference.id) == ["vid-1"])
        #expect(links.first?.title == "视频")

        let imageURL = try #require(URL(string: "artifact://img-1"))
        let videoURL = try #require(URL(string: "artifact://vid-1/v1/content.mp4"))
        #expect(ArtifactReference.pixelSizeKey(for: imageURL) == "artifact://img-1")
        #expect(ArtifactReference.pixelSizeKey(for: videoURL) == "artifact://vid-1/v1/content.mp4")
        #expect(ArtifactReference.pixelSizeKey(for: URL(fileURLWithPath: "/tmp/a.png")) == "/tmp/a.png")
    }

    @Test("extractLinks 屏蔽带可选标题的 Markdown 图片语法，避免裸链扫描重复收卡")
    func extractLinksExcludesImageSyntaxWithOptionalTitle() throws {
        let markdown = """
        ![封面](artifact://img-1 "标题")
        ![封面](artifact://img-1 '标题')
        ![封面](artifact://img-1 (标题))
        [视频](artifact://vid-1)
        """
        let links = ArtifactReference.extractLinks(from: markdown)
        #expect(links.map(\.reference.id) == ["vid-1"])
        #expect(links.first?.title == "视频")
        #expect(ArtifactReference.extractLinks(from: "![封面](artifact://img-1 \"标题\")").isEmpty)
        #expect(ArtifactReference.extractLinks(from: "![封面](artifact://img-1 '标题')").isEmpty)
        #expect(ArtifactReference.extractLinks(from: "![封面](artifact://img-1 (标题))").isEmpty)
    }

    @Test("卡片时间副标题与时长格式化")
    func shortStampAndDurationFormatting() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 20, hour: 15, minute: 30)))
        let today = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 20, hour: 9, minute: 5)))
        let yesterday = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 19, hour: 21, minute: 8)))
        let sameYear = try #require(calendar.date(from: DateComponents(year: 2026, month: 3, day: 2, hour: 7, minute: 4)))
        let lastYear = try #require(calendar.date(from: DateComponents(year: 2025, month: 3, day: 2, hour: 7, minute: 4)))
        let withinWeek = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 8)))
        let weekAgo = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 13, hour: 8)))
        #expect(ArtifactTimeFormat.shortStamp(today, now: now, calendar: calendar) == "09:05")
        #expect(ArtifactTimeFormat.shortStamp(yesterday, now: now, calendar: calendar) == L("昨天", "Yesterday"))
        // 7 天内显示星期（不含数字日期），再往前显示 M/d
        let weekday = ArtifactTimeFormat.shortStamp(withinWeek, now: now, calendar: calendar)
        #expect(!weekday.contains("/") && !weekday.isEmpty)
        #expect(ArtifactTimeFormat.shortStamp(weekAgo, now: now, calendar: calendar) == "12/13")
        #expect(ArtifactTimeFormat.shortStamp(sameYear, now: now, calendar: calendar) == "3/2")
        #expect(ArtifactTimeFormat.shortStamp(lastYear, now: now, calendar: calendar) == "2025/3/2")
        #expect(ArtifactTimeFormat.durationText(12_000) == "0:12")
        #expect(ArtifactTimeFormat.durationText(3_723_000) == "1:02:03")
    }
}
