import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import LuluBotCore

/// 语音识别失败的原因（文案直接作为提示显示在客户端）
enum SpeechTranscriptionError: LocalizedError, Equatable {
    /// 未配置密钥（带 server 上密钥文件的路径，提示里显示）
    case notConfigured(keyFilePath: String)
    case unsupportedAudio
    case tooLarge
    case tooLong
    case http(status: Int, message: String)
    case badResponse

    var errorDescription: String? {
        switch self {
        case .notConfigured(let keyFilePath):
            L(
                "未配置语音识别：请在 server 上设置环境变量 \(SpeechTranscriber.apiKeyEnvName)，或把密钥写入 \(keyFilePath)",
                "Speech recognition isn't configured: set \(SpeechTranscriber.apiKeyEnvName) on the server, or put the key in \(keyFilePath)"
            )
        case .unsupportedAudio:
            L("语音识别只支持 16-bit PCM WAV", "Speech recognition only supports 16-bit PCM WAV")
        case .tooLarge:
            L("录音太大，无法识别", "The recording is too large to recognize")
        case .tooLong:
            L("录音太长，无法识别", "The recording is too long to recognize")
        case .http(let status, let message):
            L("语音识别失败（\(status)）：\(message)", "Speech recognition failed (\(status)): \(message)")
        case .badResponse:
            L("语音识别服务应答格式不对", "Unexpected response from the speech recognition service")
        }
    }
}

/// 语音转文字：把客户端传来的 WAV 交给 DeepSeek ASR（`POST /v1/tools/asr`，multipart 字段 `file`）。
/// 密钥只在 server 上：环境变量优先，其次 `BotStore.speechAPIKeyFileURL`；密钥不进日志与错误文案
struct SpeechTranscriber: Sendable {
    /// 发一次 HTTP 请求，返回状态码与响应体（测试注入假实现）
    typealias Send = @Sendable (URLRequest) async throws -> (status: Int, body: Data)

    /// DeepSeek 语音识别接口
    static let endpoint = URL(string: "https://api.deepseek.com/v1/tools/asr")!
    /// 读取 API Key 的环境变量名
    static let apiKeyEnvName = "DEEPSEEK_API_KEY"
    /// 接口允许的最大音频体积（8 MiB）
    static let maxBytes = 8 << 20
    /// 接口允许的最长音频时长（秒）
    static let maxDuration: TimeInterval = 120
    /// 可重试错误最多重试的次数（不含首次）
    static let maxRetries = 2
    /// 指数退避的首次等待，之后每次翻倍
    static let retryBaseDelay: Duration = .milliseconds(500)
    /// 可以退避重试的状态码（限流、服务不可用、网关超时）
    static let retryableStatuses: Set<Int> = [429, 503, 504]
    /// 单次请求超时（秒）
    static let requestTimeout: TimeInterval = 60
    /// 上传时用的文件名
    static let uploadFileName = "a.wav"
    /// 错误文案里保留的服务端原话最大字符数
    private static let maxErrorMessageLength = 200

    let apiKey: @Sendable () -> String?
    /// 密钥文件路径（用户目录缩写成 ~），只用于未配置时的提示
    let keyFilePath: String
    let send: Send
    let sleep: @Sendable (Duration) async throws -> Void

    init(
        apiKey: @escaping @Sendable () -> String?,
        keyFilePath: String,
        send: @escaping Send,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.apiKey = apiKey
        self.keyFilePath = keyFilePath
        self.send = send
        self.sleep = sleep
    }

    /// 真实环境：每次调用时重新读取密钥（改了文件不用重启 server）
    static func live(store: BotStore) -> SpeechTranscriber {
        let keyFileURL = store.speechAPIKeyFileURL
        return SpeechTranscriber(
            apiKey: { resolveAPIKey(environment: ProcessInfo.processInfo.environment, keyFileURL: keyFileURL) },
            keyFilePath: displayPath(keyFileURL.path, home: NSHomeDirectory()),
            send: { request in
                let (data, response) = try await URLSession.shared.data(for: request)
                return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
            }
        )
    }

    /// 用户目录下的路径缩写成 `~/…`
    static func displayPath(_ path: String, home: String) -> String {
        let prefix = home.hasSuffix("/") ? home : home + "/"
        return path.hasPrefix(prefix) ? "~/" + path.dropFirst(prefix.count) : path
    }

    /// 环境变量优先，其次密钥文件（去掉首尾空白）；都没有返回 nil
    static func resolveAPIKey(environment: [String: String], keyFileURL: URL) -> String? {
        if let value = environment[apiKeyEnvName]?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
            return value
        }
        let fromFile = (try? String(contentsOf: keyFileURL, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        return fromFile?.isEmpty == false ? fromFile : nil
    }

    /// 识别一段 WAV，返回文字（可能为空串，表示没听到内容）
    func transcribe(_ wav: Data) async throws -> String {
        guard let key = apiKey() else { throw SpeechTranscriptionError.notConfigured(keyFilePath: keyFilePath) }
        guard let info = WAVAudio.info(of: wav), info.bitsPerSample == WAVAudio.bitsPerSample else {
            throw SpeechTranscriptionError.unsupportedAudio
        }
        guard wav.count <= Self.maxBytes else { throw SpeechTranscriptionError.tooLarge }
        guard info.duration <= Self.maxDuration else { throw SpeechTranscriptionError.tooLong }

        let request = Self.makeRequest(wav: wav, apiKey: key)
        var attempt = 0
        while true {
            let (status, body) = try await send(request)
            if (200..<300).contains(status) {
                guard let text = Self.parseText(body) else { throw SpeechTranscriptionError.badResponse }
                return text
            }
            guard Self.retryableStatuses.contains(status), attempt < Self.maxRetries else {
                throw SpeechTranscriptionError.http(status: status, message: Self.errorMessage(body))
            }
            try await sleep(Self.retryDelay(attempt: attempt))
            attempt += 1
        }
    }

    /// 第 attempt 次重试前的等待：0.5s、1s……
    static func retryDelay(attempt: Int) -> Duration {
        retryBaseDelay * (1 << attempt)
    }

    static func makeRequest(wav: Data, apiKey: String, boundary: String = "lulubot-\(UUID().uuidString)") -> URLRequest {
        var request = URLRequest(url: endpoint, timeoutInterval: requestTimeout)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = multipartBody(wav: wav, boundary: boundary)
        return request
    }

    static func multipartBody(wav: Data, boundary: String) -> Data {
        var body = Data()
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"file\"; filename=\"\(uploadFileName)\"\r\n".utf8))
        body.append(Data("Content-Type: audio/wav\r\n\r\n".utf8))
        body.append(wav)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        return body
    }

    /// 成功应答：`{"request_id","text","duration_ms"}`
    private struct Response: Decodable {
        let text: String
    }

    static func parseText(_ body: Data) -> String? {
        (try? JSONDecoder().decode(Response.self, from: body))?.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 失败应答里的原话：优先 `error.message` / `message`，否则原文截断
    static func errorMessage(_ body: Data) -> String {
        let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        let message = ((object?["error"] as? [String: Any])?["message"] as? String)
            ?? (object?["message"] as? String)
            ?? String(decoding: body, as: UTF8.self)
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        return String(trimmed.prefix(maxErrorMessageLength))
    }
}
