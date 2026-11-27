import Foundation

/// DeepSeek OCR 接口配置（保存在 ~/.agentbot/deepseek.json 或通过 DEEPSEEK_API_KEY 注入）
public struct DeepSeekToolsConfig: Codable, Equatable, Sendable {
    public static let defaultBaseURL = "https://api.deepseek.com"
    public static let apiKeyEnvName = "DEEPSEEK_API_KEY"

    public var apiKey: String
    public var baseURL: String

    public init(apiKey: String = "", baseURL: String = DeepSeekToolsConfig.defaultBaseURL) {
        self.apiKey = apiKey
        self.baseURL = baseURL
    }

    public var isConfigured: Bool {
        !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// DeepSeek OCR 接口错误
public enum DeepSeekToolsError: Error, LocalizedError {
    case notConfigured
    case invalidEndpoint(String)
    case httpError(Int, String)
    case emptyResponse

    public var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "未配置 DeepSeek API Key（请设置 DEEPSEEK_API_KEY 或在设置中填写）"
        case .invalidEndpoint(let raw):
            return "无效的 DeepSeek API 地址：\(raw)"
        case .httpError(let code, let body):
            return "DeepSeek API 请求失败 (HTTP \(code))：\(body)"
        case .emptyResponse:
            return "DeepSeek API 未返回有效文本"
        }
    }
}

/// DeepSeek 官方 OCR (/v1/tools/ocr) 客户端
public final class DeepSeekToolsClient: @unchecked Sendable {
    private static let requestTimeoutSeconds: TimeInterval = 30

    public let config: DeepSeekToolsConfig
    private let session: URLSession

    public init(config: DeepSeekToolsConfig, session: URLSession = .shared) {
        self.config = config
        self.session = session
    }

    /// 调用 POST /v1/tools/ocr 识别图片或文档中的文本/Markdown
    public func recognizeOCR(fileURL: URL, prompt: String? = nil) async throws -> String {
        guard config.isConfigured else { throw DeepSeekToolsError.notConfigured }
        let endpoint = config.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/v1/tools/ocr"
        guard let url = URL(string: endpoint) else {
            throw DeepSeekToolsError.invalidEndpoint(endpoint)
        }

        let fileData = try Data(contentsOf: fileURL)
        var fields: [String: String] = [:]
        if let prompt, !prompt.isEmpty {
            fields["prompt"] = prompt
        }

        let boundary = "Boundary-\(UUID().uuidString)"
        let body = Self.buildMultipartBody(
            boundary: boundary,
            fileFieldName: "file",
            fileName: fileURL.lastPathComponent,
            mimeType: Self.mimeType(for: fileURL.pathExtension),
            fileData: fileData,
            textFields: fields
        )

        var request = URLRequest(url: url, timeoutInterval: Self.requestTimeoutSeconds)
        request.httpMethod = "POST"
        request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body

        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw DeepSeekToolsError.httpError(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }
        guard let extracted = Self.extractText(from: data) else {
            throw DeepSeekToolsError.emptyResponse
        }
        return extracted
    }

    public static func buildMultipartBody(
        boundary: String,
        fileFieldName: String,
        fileName: String,
        mimeType: String,
        fileData: Data,
        textFields: [String: String]
    ) -> Data {
        var body = Data()
        for (key, value) in textFields.sorted(by: { $0.key < $1.key }) {
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"\(key)\"\r\n\r\n".utf8))
            body.append(Data("\(value)\r\n".utf8))
        }
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"\(fileFieldName)\"; filename=\"\(fileName)\"\r\n".utf8))
        body.append(Data("Content-Type: \(mimeType)\r\n\r\n".utf8))
        body.append(fileData)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        return body
    }

    public static func extractText(from data: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            let raw = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (raw?.isEmpty == false) ? raw : nil
        }
        for key in ["text", "markdown", "content"] {
            if let str = obj[key] as? String {
                let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        if let pages = obj["pages"] as? [[String: Any]] {
            let joined = pages.compactMap { page -> String? in
                (page["markdown"] as? String) ?? (page["text"] as? String) ?? (page["content"] as? String)
            }
            .joined(separator: "\n\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty { return joined }
        }
        return nil
    }

    private static func mimeType(for ext: String) -> String {
        switch ext.lowercased() {
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "webp": return "image/webp"
        case "pdf": return "application/pdf"
        default: return "application/octet-stream"
        }
    }
}
