import Foundation
import Testing
@testable import LuluBotCore
@testable import LuluBotIM

@Suite("飞书本地图片上传与渲染测试", .serialized)
struct FeishuImageUploadTests {

    /// 最小有效 PNG 字节头，供单测临时图片文件复用
    private static let samplePNGBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x01, 0x02, 0x03])
    /// 最小有效 JPEG 字节头，供单测临时图片文件复用
    private static let sampleJPEGBytes = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46])

    // MARK: - 1. FeishuAPIClient.uploadImage

    @Test("uploadImage 构造 multipart/form-data 请求并解析 data.image_key")
    func uploadImageMultipartAndParseKey() async throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pngURL = tempDir.appendingPathComponent("diagram.png")
        try Self.samplePNGBytes.write(to: pngURL)

        let captured = LockedRequestStore()
        let session = makeMockSession { request in
            let body = readBody(from: request)
            captured.append(CapturedRequest(
                method: request.httpMethod ?? "",
                path: request.url?.path ?? "",
                contentType: request.value(forHTTPHeaderField: "Content-Type") ?? "",
                authorization: request.value(forHTTPHeaderField: "Authorization") ?? "",
                body: body
            ))

            let path = request.url?.path ?? ""
            if path.hasSuffix("/tenant_access_token/internal") {
                return Self.jsonResponse(url: request.url!, object: [
                    "code": 0,
                    "tenant_access_token": "t-upload-token",
                    "expire": 7200
                ])
            }
            if path == "/open-apis/im/v1/images" {
                return Self.jsonResponse(url: request.url!, object: [
                    "code": 0,
                    "data": ["image_key": "img_v3_uploaded_001"]
                ])
            }
            return Self.jsonResponse(url: request.url!, object: ["code": 999, "msg": "unexpected \(path)"])
        }
        defer { ImageUploadMockURLProtocol.handler = nil }

        let api = FeishuAPIClient(
            config: FeishuChannelConfig(appId: "cli_test", appSecret: "sec_test"),
            session: session
        )
        let imageKey = try await api.uploadImage(fileURL: pngURL)
        #expect(imageKey == "img_v3_uploaded_001")

        let calls = captured.snapshot()
        #expect(calls.count == 2)
        let uploadCall = calls[1]
        #expect(uploadCall.method == "POST")
        #expect(uploadCall.path == "/open-apis/im/v1/images")
        #expect(uploadCall.authorization == "Bearer t-upload-token")
        #expect(uploadCall.contentType.hasPrefix("multipart/form-data; boundary="))

        let boundary = String(uploadCall.contentType.dropFirst("multipart/form-data; boundary=".count))
        let bodyString = String(decoding: uploadCall.body, as: UTF8.self)
        #expect(bodyString.contains("--\(boundary)\r\n"))
        #expect(bodyString.contains("Content-Disposition: form-data; name=\"image_type\"\r\n\r\nmessage\r\n"))
        #expect(bodyString.contains("Content-Disposition: form-data; name=\"image\"; filename=\"diagram.png\"\r\n"))
        #expect(bodyString.contains("Content-Type: image/png\r\n\r\n"))
        #expect(bodyString.contains("\r\n--\(boundary)--\r\n"))
        #expect(uploadCall.body.range(of: Self.samplePNGBytes) != nil)
    }

    @Test("uploadImage 对不存在文件、空文件与不支持扩展名抛出错误")
    func uploadImageValidationErrors() async throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let api = FeishuAPIClient(config: FeishuChannelConfig(appId: "cli_test", appSecret: "sec_test"))

        let missingURL = tempDir.appendingPathComponent("missing.png")
        await #expect(throws: IMChannelError.self) {
            _ = try await api.uploadImage(fileURL: missingURL)
        }

        let txtURL = tempDir.appendingPathComponent("notes.txt")
        try Data("hello".utf8).write(to: txtURL)
        await #expect(throws: IMChannelError.self) {
            _ = try await api.uploadImage(fileURL: txtURL)
        }

        let emptyPNG = tempDir.appendingPathComponent("empty.png")
        try Data().write(to: emptyPNG)
        await #expect(throws: IMChannelError.self) {
            _ = try await api.uploadImage(fileURL: emptyPNG)
        }
    }

    // MARK: - 2. Markdown 本地图片提取、去重、跳过代码块与失败降级

    @Test("Markdown 本地图片解析支持 file://、尖括号空格路径、去重、跳过代码块/远程/img_ 并优雅降级")
    func resolveMarkdownLocalImagesEdgeCases() async throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let archPNG = tempDir.appendingPathComponent("arch.png")
        let failJPG = tempDir.appendingPathComponent("fail.jpg")
        let spacePNG = tempDir.appendingPathComponent("my shot.png")
        let missingPNG = tempDir.appendingPathComponent("not-found.png")
        try Self.samplePNGBytes.write(to: archPNG)
        try Self.sampleJPEGBytes.write(to: failJPG)
        try Self.samplePNGBytes.write(to: spacePNG)

        let archFileURL = archPNG.absoluteString // file:///...
        let uploadedPaths = LockedStringList()

        let markdown = """
        看下架构图：
        ![架构图](\(archPNG.path))
        再看一次同一张（file:// 应去重）：
        ![架构图副本](\(archFileURL))
        带空格路径：
        ![截图](<\(spacePNG.path)>)
        远程与已有 key 不处理：
        ![官网](https://example.com/logo.png)
        ![已有](img_v2_existing_999)
        行内代码不处理：`![inline](\(archPNG.path))` 以及 ``![double](\(archPNG.path))``
        ```markdown
        ![fenced](\(archPNG.path))
        ```
        ~~~
        ![tilde](\(archPNG.path))
        ~~~
        上传失败与不存在文件保留原文：
        ![会失败](\(failJPG.path))
        ![不存在](\(missingPNG.path))
        """

        let rewritten = await FeishuLocalImageResolver.resolveMarkdownImages(in: markdown) { fileURL in
            uploadedPaths.append(fileURL.standardizedFileURL.path)
            if fileURL.lastPathComponent == "fail.jpg" {
                throw IMChannelError.apiError(code: 500, message: "mock upload failed")
            }
            if fileURL.lastPathComponent == "arch.png" {
                return "img_v3_arch"
            }
            if fileURL.lastPathComponent == "my shot.png" {
                return "img_v3_space"
            }
            return "img_v3_other"
        }

        // arch.png 虽以绝对路径和 file:// 出现两次，只应上传一次；fail.jpg 尝试一次；missing.png 不触发上传
        let uploads = uploadedPaths.snapshot()
        #expect(uploads.filter { $0 == archPNG.standardizedFileURL.path }.count == 1)
        #expect(uploads.filter { $0 == spacePNG.standardizedFileURL.path }.count == 1)
        #expect(uploads.filter { $0 == failJPG.standardizedFileURL.path }.count == 1)
        #expect(!uploads.contains(missingPNG.standardizedFileURL.path))

        // 成功上传的路径被替换为 image_key
        #expect(rewritten.contains("![架构图](img_v3_arch)"))
        #expect(rewritten.contains("![架构图副本](img_v3_arch)"))
        #expect(rewritten.contains("![截图](img_v3_space)"))

        // 远程链接、已有 img_ key、行内代码、围栏代码块保持原样
        #expect(rewritten.contains("![官网](https://example.com/logo.png)"))
        #expect(rewritten.contains("![已有](img_v2_existing_999)"))
        #expect(rewritten.contains("`![inline](\(archPNG.path))`"))
        #expect(rewritten.contains("``![double](\(archPNG.path))``"))
        #expect(rewritten.contains("```markdown\n![fenced](\(archPNG.path))\n```"))
        #expect(rewritten.contains("~~~\n![tilde](\(archPNG.path))\n~~~"))

        // 上传失败与不存在的文件安全保留原文
        #expect(rewritten.contains("![会失败](\(failJPG.path))"))
        #expect(rewritten.contains("![不存在](\(missingPNG.path))"))
    }

    @Test("sendMarkdownReply 端到端自动上传本地图片并发送 Schema 2.0 交互卡片")
    func sendMarkdownReplyUploadsLocalImages() async throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let chartURL = tempDir.appendingPathComponent("chart.png")
        try Self.samplePNGBytes.write(to: chartURL)

        let captured = LockedRequestStore()
        let session = makeMockSession { request in
            let body = readBody(from: request)
            captured.append(CapturedRequest(
                method: request.httpMethod ?? "",
                path: request.url?.path ?? "",
                contentType: request.value(forHTTPHeaderField: "Content-Type") ?? "",
                authorization: request.value(forHTTPHeaderField: "Authorization") ?? "",
                body: body
            ))

            let path = request.url?.path ?? ""
            if path.hasSuffix("/tenant_access_token/internal") {
                return Self.jsonResponse(url: request.url!, object: [
                    "code": 0,
                    "tenant_access_token": "t-md-token",
                    "expire": 7200
                ])
            }
            if path == "/open-apis/im/v1/images" {
                return Self.jsonResponse(url: request.url!, object: [
                    "code": 0,
                    "data": ["image_key": "img_v3_chart_88"]
                ])
            }
            if path == "/open-apis/im/v1/messages/om_user_1/reply" {
                return Self.jsonResponse(url: request.url!, object: [
                    "code": 0,
                    "data": ["message_id": "om_reply_1"]
                ])
            }
            return Self.jsonResponse(url: request.url!, object: ["code": 999, "msg": "unexpected \(path)"])
        }
        defer { ImageUploadMockURLProtocol.handler = nil }

        let api = FeishuAPIClient(
            config: FeishuChannelConfig(appId: "cli_test", appSecret: "sec_test"),
            session: session
        )
        let target = IMReplyTarget(chatId: "oc_1", replyToMessageId: "om_user_1", chatType: .direct)
        try await api.sendMarkdownReply("分析完成：\n![趋势图](\(chartURL.path))", to: target)

        let calls = captured.snapshot()
        #expect(calls.count == 3)
        #expect(calls[1].path == "/open-apis/im/v1/images")
        #expect(calls[2].path == "/open-apis/im/v1/messages/om_user_1/reply")

        let replyEnvelope = try #require(JSONSerialization.jsonObject(with: calls[2].body) as? [String: Any])
        #expect(replyEnvelope["msg_type"] as? String == "interactive")
        let cardContentString = try #require(replyEnvelope["content"] as? String)
        let cardJSON = try #require(JSONSerialization.jsonObject(with: Data(cardContentString.utf8)) as? [String: Any])
        #expect(cardJSON["schema"] as? String == "2.0")
        let bodyObj = try #require(cardJSON["body"] as? [String: Any])
        let elements = try #require(bodyObj["elements"] as? [[String: Any]])
        #expect(elements.count == 2)
        #expect(elements[0]["tag"] as? String == "markdown")
        #expect(elements[0]["content"] as? String == "分析完成：")
        #expect(elements[1]["tag"] as? String == "img")
        #expect(elements[1]["img_key"] as? String == "img_v3_chart_88")
        #expect((elements[1]["alt"] as? [String: Any])?["tag"] as? String == "plain_text")
        #expect((elements[1]["alt"] as? [String: Any])?["content"] as? String == "趋势图")
        #expect(elements[1]["preview"] as? Bool == true)
        #expect(elements[1]["scale_type"] as? String == "fit_horizontal")
        #expect(elements[1]["margin"] == nil)
    }

    @Test("interactiveCardJSON 普通无图片 Markdown 保持单个 markdown 元素")
    func interactiveCardJSONPlainMarkdownSingleElement() throws {
        let markdown = "\n  普通标题\n\n正文段落，不含独占行飞书图片\n"
        let cardString = try FeishuMarkdownFormatter.interactiveCardJSON(markdown: markdown)
        let cardJSON = try #require(JSONSerialization.jsonObject(with: Data(cardString.utf8)) as? [String: Any])
        #expect(cardJSON["schema"] as? String == "2.0")

        let elements = try #require((cardJSON["body"] as? [String: Any])?["elements"] as? [[String: Any]])
        #expect(elements.count == 1)
        #expect(elements[0]["tag"] as? String == "markdown")
        #expect(elements[0]["content"] as? String == markdown)
    }

    @Test("interactiveCardJSON 将图文混排拆分为 [markdown, img, markdown] 并裁剪首尾空行")
    func interactiveCardJSONSplitsStandaloneImages() throws {
        let markdown = """

        第一段说明


        ![图一](img_v3_001)


        第二段说明
        - 列表项 A
          - 缩进子项

        """
        let cardString = try FeishuMarkdownFormatter.interactiveCardJSON(markdown: markdown)
        let cardJSON = try #require(JSONSerialization.jsonObject(with: Data(cardString.utf8)) as? [String: Any])
        #expect(cardJSON["schema"] as? String == "2.0")

        let bodyObj = try #require(cardJSON["body"] as? [String: Any])
        let elements = try #require(bodyObj["elements"] as? [[String: Any]])
        #expect(elements.count == 3)

        #expect(elements[0]["tag"] as? String == "markdown")
        #expect(elements[0]["content"] as? String == "第一段说明")

        #expect(elements[1]["tag"] as? String == "img")
        #expect(elements[1]["img_key"] as? String == "img_v3_001")
        #expect((elements[1]["alt"] as? [String: Any])?["tag"] as? String == "plain_text")
        #expect((elements[1]["alt"] as? [String: Any])?["content"] as? String == "图一")
        #expect(elements[1]["preview"] as? Bool == true)
        #expect(elements[1]["scale_type"] as? String == "fit_horizontal")
        #expect(elements[1]["margin"] == nil)

        #expect(elements[2]["tag"] as? String == "markdown")
        #expect(elements[2]["content"] as? String == "第二段说明\n- 列表项 A\n  - 缩进子项")
    }

    @Test("interactiveCardJSON 连续多张独占行图片正确拆分为多个 img 元素")
    func interactiveCardJSONSplitsConsecutiveStandaloneImages() throws {
        let markdown = """
        前置说明
        ![图A](img_v3_a)
        ![图B](img_v3_b)

        ![图C](img_v3_c)
        """
        let cardString = try FeishuMarkdownFormatter.interactiveCardJSON(markdown: markdown)
        let cardJSON = try #require(JSONSerialization.jsonObject(with: Data(cardString.utf8)) as? [String: Any])
        let elements = try #require((cardJSON["body"] as? [String: Any])?["elements"] as? [[String: Any]])
        #expect(elements.count == 4)

        #expect(elements[0]["tag"] as? String == "markdown")
        #expect(elements[0]["content"] as? String == "前置说明")

        #expect(elements[1]["tag"] as? String == "img")
        #expect(elements[1]["img_key"] as? String == "img_v3_a")
        #expect((elements[1]["alt"] as? [String: Any])?["content"] as? String == "图A")

        #expect(elements[2]["tag"] as? String == "img")
        #expect(elements[2]["img_key"] as? String == "img_v3_b")
        #expect((elements[2]["alt"] as? [String: Any])?["content"] as? String == "图B")

        #expect(elements[3]["tag"] as? String == "img")
        #expect(elements[3]["img_key"] as? String == "img_v3_c")
        #expect((elements[3]["alt"] as? [String: Any])?["content"] as? String == "图C")
        #expect(elements[3]["preview"] as? Bool == true)
        #expect(elements[3]["scale_type"] as? String == "fit_horizontal")
        #expect(elements[3]["margin"] == nil)
    }

    @Test("interactiveCardJSON 跳过围栏代码块、非 img_ 链接与行内图片，支持纯图片与空 alt")
    func interactiveCardJSONSkipsCodeFencesAndNonStandaloneImages() throws {
        // 仅围栏代码块内含飞书图片时，保持单 markdown 元素不变
        let codeFenceOnly = """
        示例：
        ```markdown
        ![代码块内](img_v3_only_in_code)
        ```
        """
        let codeOnlyCard = try FeishuMarkdownFormatter.interactiveCardJSON(markdown: codeFenceOnly)
        let codeOnlyJSON = try #require(JSONSerialization.jsonObject(with: Data(codeOnlyCard.utf8)) as? [String: Any])
        let codeOnlyElements = try #require((codeOnlyJSON["body"] as? [String: Any])?["elements"] as? [[String: Any]])
        #expect(codeOnlyElements.count == 1)
        #expect(codeOnlyElements[0]["tag"] as? String == "markdown")
        #expect(codeOnlyElements[0]["content"] as? String == codeFenceOnly)

        let markdown = """
        ```markdown
        ![代码块内](img_v3_in_code)
        ```
        ~~~
        ![波浪线块内](img_v3_in_tilde)
        ~~~
        ![外链](https://example.com/a.png)
        行内混排 ![内联](img_v3_inline) 文本
        ![双图同行A](img_v3_a) ![双图同行B](img_v3_b)

        ![](img_v3_empty_alt)
        """
        let cardString = try FeishuMarkdownFormatter.interactiveCardJSON(markdown: markdown)
        let cardJSON = try #require(JSONSerialization.jsonObject(with: Data(cardString.utf8)) as? [String: Any])
        let elements = try #require((cardJSON["body"] as? [String: Any])?["elements"] as? [[String: Any]])
        #expect(elements.count == 2)

        #expect(elements[0]["tag"] as? String == "markdown")
        let mdContent = try #require(elements[0]["content"] as? String)
        #expect(mdContent.contains("![代码块内](img_v3_in_code)"))
        #expect(mdContent.contains("![波浪线块内](img_v3_in_tilde)"))
        #expect(mdContent.contains("![外链](https://example.com/a.png)"))
        #expect(mdContent.contains("行内混排 ![内联](img_v3_inline) 文本"))
        #expect(mdContent.contains("![双图同行A](img_v3_a) ![双图同行B](img_v3_b)"))
        #expect(!mdContent.hasSuffix("\n"))

        #expect(elements[1]["tag"] as? String == "img")
        #expect(elements[1]["img_key"] as? String == "img_v3_empty_alt")
        #expect((elements[1]["alt"] as? [String: Any])?["content"] as? String == "")
        #expect(elements[1]["margin"] == nil)

        // 纯单张图片消息
        let imageOnlyCard = try FeishuMarkdownFormatter.interactiveCardJSON(markdown: "![封面](img_v3_only)")
        let imageOnlyJSON = try #require(JSONSerialization.jsonObject(with: Data(imageOnlyCard.utf8)) as? [String: Any])
        let imageOnlyElements = try #require((imageOnlyJSON["body"] as? [String: Any])?["elements"] as? [[String: Any]])
        #expect(imageOnlyElements.count == 1)
        #expect(imageOnlyElements[0]["tag"] as? String == "img")
        #expect(imageOnlyElements[0]["img_key"] as? String == "img_v3_only")
    }

    // MARK: - 3. A2UI Image 组件本地图片支持

    @Test("FeishuChannelDriver sendCard 与 updateCard 自动上传 A2UI Image 本地路径并转译为飞书 2.0 img 元素")
    func driverSendAndUpdateCardUploadsLocalImages() async throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let localPNG = tempDir.appendingPathComponent("preview.png")
        let updatedJPG = tempDir.appendingPathComponent("updated.jpg")
        try Self.samplePNGBytes.write(to: localPNG)
        try Self.sampleJPEGBytes.write(to: updatedJPG)

        let captured = LockedRequestStore()
        let uploadCounter = LockedCounter()

        let session = makeMockSession { request in
            let body = readBody(from: request)
            captured.append(CapturedRequest(
                method: request.httpMethod ?? "",
                path: request.url?.path ?? "",
                contentType: request.value(forHTTPHeaderField: "Content-Type") ?? "",
                authorization: request.value(forHTTPHeaderField: "Authorization") ?? "",
                body: body
            ))

            let path = request.url?.path ?? ""
            if path.hasSuffix("/tenant_access_token/internal") {
                return Self.jsonResponse(url: request.url!, object: [
                    "code": 0,
                    "tenant_access_token": "t-card-img-token",
                    "expire": 7200
                ])
            }
            if path == "/open-apis/im/v1/images" {
                let seq = uploadCounter.increment()
                return Self.jsonResponse(url: request.url!, object: [
                    "code": 0,
                    "data": ["image_key": "img_v3_card_\(seq)"]
                ])
            }
            if path == "/open-apis/im/v1/messages/om_req_1/reply" {
                return Self.jsonResponse(url: request.url!, object: [
                    "code": 0,
                    "data": ["message_id": "om_card_msg_1"]
                ])
            }
            if path == "/open-apis/im/v1/messages/om_card_msg_1" && request.httpMethod == "PATCH" {
                return Self.jsonResponse(url: request.url!, object: ["code": 0])
            }
            return Self.jsonResponse(url: request.url!, object: ["code": 999, "msg": "unexpected \(path)"])
        }
        defer { ImageUploadMockURLProtocol.handler = nil }

        let driver = FeishuChannelDriver(
            channelId: "feishu-1",
            config: FeishuChannelConfig(appId: "cli_test", appSecret: "sec_test"),
            session: session
        )

        // sendCard：包含绝对路径、同文件 file://（应去重）、@path 绑定不存在路径（应降级）、远程链接与已有 img_key
        let initialSurface = BotSurface(
            id: "surf-img-1",
            botId: "bot-1",
            mode: .interactive,
            status: .active,
            title: "图片预览",
            components: [
                [
                    "id": .string("root"),
                    "component": .string("Column"),
                    "children": .array([
                        .string("img_local"),
                        .string("img_file_dup"),
                        .string("img_missing"),
                        .string("img_web"),
                        .string("img_existing")
                    ])
                ],
                ["id": .string("img_local"), "component": .string("Image"), "url": .string(localPNG.path), "alt": .string("本地预览")],
                ["id": .string("img_file_dup"), "component": .string("Image"), "url": .string(localPNG.absoluteString), "alt": .string("重复引用")],
                ["id": .string("img_missing"), "component": .string("Image"), "url": .object(["@path": .string("/missingPath")]), "alt": .string("缺失图")],
                ["id": .string("img_web"), "component": .string("Image"), "url": .string("https://example.com/pic.png"), "alt": .string("外链")],
                ["id": .string("img_existing"), "component": .string("Image"), "url": .string("img_v2_keep"), "alt": .string("已有")]
            ],
            data: [
                "missingPath": .string(tempDir.appendingPathComponent("absent.png").path)
            ]
        )

        let target = IMReplyTarget(chatId: "oc_1", replyToMessageId: "om_req_1", chatType: .direct)
        let messageId = try await driver.sendCard(initialSurface, to: target)
        #expect(messageId == "om_card_msg_1")
        #expect(uploadCounter.value == 1)

        // 验证发送出的卡片 JSON 元素
        let sendCalls = captured.snapshot()
        let replyCall = try #require(sendCalls.first { $0.path == "/open-apis/im/v1/messages/om_req_1/reply" })
        let replyEnvelope = try #require(JSONSerialization.jsonObject(with: replyCall.body) as? [String: Any])
        let sentCardStr = try #require(replyEnvelope["content"] as? String)
        let sentCard = try #require(JSONSerialization.jsonObject(with: Data(sentCardStr.utf8)) as? [String: Any])
        #expect(sentCard["schema"] as? String == "2.0")
        let sentElements = try #require((sentCard["body"] as? [String: Any])?["elements"] as? [[String: Any]])
        #expect(sentElements.count == 5)

        // 本地路径与 file:// 均转译为飞书 2.0 img 元素且复用同一个 img_key
        #expect(sentElements[0]["tag"] as? String == "img")
        #expect(sentElements[0]["img_key"] as? String == "img_v3_card_1")
        #expect((sentElements[0]["alt"] as? [String: Any])?["content"] as? String == "本地预览")

        #expect(sentElements[1]["tag"] as? String == "img")
        #expect(sentElements[1]["img_key"] as? String == "img_v3_card_1")

        // 缺失本地文件优雅降级为 markdown 链接，不中断发送
        #expect(sentElements[2]["tag"] as? String == "markdown")

        // 外链保持 markdown 链接，已有 img_ 保持 img 元素
        #expect(sentElements[3]["tag"] as? String == "markdown")
        #expect(sentElements[3]["content"] as? String == "[外链](https://example.com/pic.png)")
        #expect(sentElements[4]["tag"] as? String == "img")
        #expect(sentElements[4]["img_key"] as? String == "img_v2_keep")

        // updateCard：使用 @path 绑定新的本地 JPG 图片
        let updatedSurface = BotSurface(
            id: "surf-img-1",
            botId: "bot-1",
            mode: .interactive,
            status: .active,
            title: "图片预览（已更新）",
            components: [
                ["id": .string("root"), "component": .string("Image"), "url": .object(["@path": .string("/photo")]), "alt": .string("更新图")]
            ],
            data: [
                "photo": .string(updatedJPG.path)
            ]
        )

        try await driver.updateCard(messageId: messageId, surface: updatedSurface)
        #expect(uploadCounter.value == 2)

        let patchCall = try #require(captured.snapshot().first { $0.method == "PATCH" && $0.path == "/open-apis/im/v1/messages/om_card_msg_1" })
        let patchEnvelope = try #require(JSONSerialization.jsonObject(with: patchCall.body) as? [String: Any])
        let patchCardStr = try #require(patchEnvelope["content"] as? String)
        let patchCard = try #require(JSONSerialization.jsonObject(with: Data(patchCardStr.utf8)) as? [String: Any])
        let patchElements = try #require((patchCard["body"] as? [String: Any])?["elements"] as? [[String: Any]])
        #expect(patchElements.count == 1)
        #expect(patchElements[0]["tag"] as? String == "img")
        #expect(patchElements[0]["img_key"] as? String == "img_v3_card_2")
        #expect((patchElements[0]["alt"] as? [String: Any])?["content"] as? String == "更新图")
    }

    // MARK: - Helpers

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lulubot-feishu-img-tests-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeMockSession(
        handler: @escaping (URLRequest) throws -> (HTTPURLResponse, Data)
    ) -> URLSession {
        ImageUploadMockURLProtocol.handler = handler
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ImageUploadMockURLProtocol.self]
        return URLSession(configuration: config)
    }

    private func readBody(from request: URLRequest) -> Data {
        if let body = request.httpBody, !body.isEmpty {
            return body
        }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }

    private static func jsonResponse(url: URL, object: [String: Any]) -> (HTTPURLResponse, Data) {
        let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
        return (response, data)
    }
}

private struct CapturedRequest: Sendable {
    let method: String
    let path: String
    let contentType: String
    let authorization: String
    let body: Data
}

private final class ImageUploadMockURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private final class LockedRequestStore: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [CapturedRequest] = []

    func append(_ request: CapturedRequest) {
        lock.lock()
        defer { lock.unlock() }
        items.append(request)
    }

    func snapshot() -> [CapturedRequest] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}

private final class LockedStringList: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []

    func append(_ value: String) {
        lock.lock()
        defer { lock.unlock() }
        items.append(value)
    }

    func snapshot() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() -> Int {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return count
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}
