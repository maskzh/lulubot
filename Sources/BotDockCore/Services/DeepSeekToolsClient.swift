import Foundation

/// DeepSeek OCR / ASR 工具接口配置（可保存在 ~/.botdock/deepseek.json 或通过 DEEPSEEK_API_KEY 注入）
public struct DeepSeekToolsConfig: Codable, Equatable, Sendable {
    /// 默认 DeepSeek API 根地址
    public static let defaultBaseURL = "https://api.deepseek.com"
    /// 环境变量名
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

    /// 优先从环境变量读取，其次从 ~/.botdock/deepseek.json 读取
    public static func load(from rootURL: URL) -> DeepSeekToolsConfig {
        if let envKey = ProcessInfo.processInfo.environment[apiKeyEnvName],
           !envKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let envBase = ProcessInfo.processInfo.environment["DEEPSEEK_BASE_URL"] ?? defaultBaseURL
            return DeepSeekToolsConfig(apiKey: envKey, baseURL: envBase)
        }
        let configFile = rootURL.appendingPathComponent("deepseek.json")
        if let data = try? Data(contentsOf: configFile),
           let decoded = try? JSONDecoder().decode(DeepSeekToolsConfig.self, from: data) {
            return decoded
        }
        return DeepSeekToolsConfig()
    }
}

/// DeepSeek 工具接口错误
public enum DeepSeekToolsError: Error, LocalizedError {
    case notConfigured
    case invalidEndpoint(String)
    case httpError(Int, String)
    case emptyResponse

    public var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "未配置 DeepSeek API Key（请设置 DEEPSEEK_API_KEY 或 ~/.botdock/deepseek.json）"
        case .invalidEndpoint(let raw):
            return "无效的 DeepSeek API 地址：\(raw)"
        case .httpError(let code, let body):
            return "DeepSeek API 请求失败 (HTTP \(code))：\(body)"
        case .emptyResponse:
            return "DeepSeek API 未返回有效文本"
        }
    }
}

/// DeepSeek 官方 OCR (/v1/tools/ocr) 与 ASR (/v1/tools/asr) 客户端
public final class DeepSeekToolsClient: @unchecked Sendable {
    /// 网络请求超时时间（秒）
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
        let mimeType = Self.mimeType(for: fileURL.pathExtension)
        var fields: [String: String] = [:]
        if let prompt, !prompt.isEmpty {
            fields["prompt"] = prompt
        }

        let boundary = "Boundary-\(UUID().uuidString)"
        let body = Self.buildMultipartBody(
            boundary: boundary,
            fileFieldName: "file",
            fileName: fileURL.lastPathComponent,
            mimeType: mimeType,
            fileData: fileData,
            textFields: fields
        )

        let data = try await postMultipart(to: url, boundary: boundary, body: body)
        guard let extracted = Self.extractText(from: data) else {
            throw DeepSeekToolsError.emptyResponse
        }
        return extracted
    }

    /// 调用 POST /v1/tools/asr 将短语音（16-bit PCM WAV / Ogg Opus，≤120s）转写为文本
    public func transcribeAudio(fileURL: URL) async throws -> String {
        guard config.isConfigured else { throw DeepSeekToolsError.notConfigured }
        let endpoint = config.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/v1/tools/asr"
        guard let url = URL(string: endpoint) else {
            throw DeepSeekToolsError.invalidEndpoint(endpoint)
        }

        let fileData = try Data(contentsOf: fileURL)
        let mimeType = Self.mimeType(for: fileURL.pathExtension)
        let boundary = "Boundary-\(UUID().uuidString)"
        let body = Self.buildMultipartBody(
            boundary: boundary,
            fileFieldName: "file",
            fileName: fileURL.lastPathComponent,
            mimeType: mimeType,
            fileData: fileData,
            textFields: [:]
        )

        let data = try await postMultipart(to: url, boundary: boundary, body: body)
        guard let extracted = Self.extractText(from: data) else {
            throw DeepSeekToolsError.emptyResponse
        }
        return extracted
    }

    private func postMultipart(to url: URL, boundary: String, body: Data) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: Self.requestTimeoutSeconds)
        request.httpMethod = "POST"
        request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body

        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let errBody = String(data: data, encoding: .utf8) ?? ""
            throw DeepSeekToolsError.httpError(http.statusCode, errBody)
        }
        return data
    }

    /// 构造标准 multipart/form-data 请求体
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
            body.append("--\(boundary)\r\n".data(using: .utf8)!)
            body.append("Content-Disposition: form-data; name=\"\(key)\"\r\n\r\n".data(using: .utf8)!)
            body.append("\(value)\r\n".data(using: .utf8)!)
        }
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"\(fileFieldName)\"; filename=\"\(fileName)\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: \(mimeType)\r\n\r\n".data(using: .utf8)!)
        body.append(fileData)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)
        return body
    }

    /// 兼容解析 DeepSeek OCR / ASR 返回的多种 JSON 文本字段结构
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
        case "wav": return "audio/wav"
        case "ogg", "opus": return "audio/ogg"
        default: return "application/octet-stream"
        }
    }
}
