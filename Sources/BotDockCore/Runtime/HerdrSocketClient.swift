import Darwin
import Foundation

/// herdr-core Unix Domain Socket JSON-RPC 2.0 通信错误
public enum HerdrSocketError: Error, LocalizedError {
    case socketNotFound
    case connectionFailed(Int32)
    case writeFailed(Int32)
    case readTimeoutOrEOF
    case invalidResponse(String)
    case rpcError(code: Int, message: String)

    public var errorDescription: String? {
        switch self {
        case .socketNotFound: return "未找到 herdr-core Socket 文件"
        case .connectionFailed(let code): return "连接 herdr.sock 失败 (errno=\(code))"
        case .writeFailed(let code): return "写入 herdr.sock 失败 (errno=\(code))"
        case .readTimeoutOrEOF: return "读取 herdr.sock 响应超时或连接关闭"
        case .invalidResponse(let raw): return "herdr-core 返回了无法解析的响应：\(raw)"
        case .rpcError(let code, let message): return "herdr-core RPC 错误 [\(code)]: \(message)"
        }
    }
}

/// JSON-RPC 2.0 请求结构（供编码与单测使用）
public struct JSONRPCRequest: Encodable, Sendable {
    public let jsonrpc: String = "2.0"
    public let id: Int
    public let method: String
    public let params: [String: String]

    public init(id: Int, method: String, params: [String: String] = [:]) {
        self.id = id
        self.method = method
        self.params = params
    }
}

/// 原生 POSIX Unix Socket 客户端，负责与 herdr-core 交换 newline-delimited JSON-RPC 2.0 消息
public final class HerdrSocketClient: @unchecked Sendable {
    /// 单次 Socket 读写超时时间（秒）
    private static let ioTimeoutSeconds: Int = 3
    /// 单次读取缓冲区大小（字节）
    private static let readBufferSize: Int = 4096

    public let socketPath: String?

    public init(socketPath: String? = nil) {
        self.socketPath = socketPath
    }

    /// 按优先级探测本机 herdr.sock 路径
    public func resolveSocketPath(fileManager: FileManager = .default) -> String? {
        if let explicit = socketPath, fileManager.fileExists(atPath: explicit) {
            return explicit
        }
        if let envPath = ProcessInfo.processInfo.environment["HERDR_SOCKET"],
           fileManager.fileExists(atPath: envPath) {
            return envPath
        }
        let home = fileManager.homeDirectoryForCurrentUser.path
        let candidates = [
            "\(home)/.config/herdr/herdr.sock",
            "\(home)/.herdr/herdr.sock",
            "\(home)/Library/Application Support/herdr/herdr.sock"
        ]
        return candidates.first { fileManager.fileExists(atPath: $0) }
    }

    /// 发送一次 JSON-RPC 2.0 请求并返回原始 JSON 对象
    public func call(method: String, params: [String: String] = [:]) throws -> [String: Any] {
        guard let path = resolveSocketPath() else {
            throw HerdrSocketError.socketNotFound
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw HerdrSocketError.connectionFailed(errno)
        }
        defer { close(fd) }

        var timeout = timeval(tv_sec: Self.ioTimeoutSeconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8CString)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count <= maxLen else {
            throw HerdrSocketError.socketNotFound
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: maxLen) { dest in
                for (i, byte) in pathBytes.enumerated() {
                    dest[i] = byte
                }
            }
        }

        let connectResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connectResult == 0 else {
            throw HerdrSocketError.connectionFailed(errno)
        }

        let req = JSONRPCRequest(id: 1, method: method, params: params)
        var payload = try JSONEncoder().encode(req)
        payload.append(0x0A) // newline-delimited JSON

        let written = payload.withUnsafeBytes { rawBuf in
            write(fd, rawBuf.baseAddress, payload.count)
        }
        guard written == payload.count else {
            throw HerdrSocketError.writeFailed(errno)
        }

        var responseData = Data()
        var buffer = [UInt8](repeating: 0, count: Self.readBufferSize)
        while true {
            let count = read(fd, &buffer, buffer.count)
            if count > 0 {
                responseData.append(contentsOf: buffer[0..<count])
                if responseData.contains(0x0A) {
                    break
                }
            } else {
                break
            }
        }

        guard let line = String(data: responseData, encoding: .utf8)?
            .split(separator: "\n", maxSplits: 1)
            .first
            .map(String.init),
              !line.isEmpty else {
            throw HerdrSocketError.readTimeoutOrEOF
        }

        guard let jsonData = line.data(using: .utf8),
              let object = try JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
            throw HerdrSocketError.invalidResponse(line)
        }

        if let err = object["error"] as? [String: Any] {
            let code = err["code"] as? Int ?? -1
            let msg = err["message"] as? String ?? "Unknown RPC error"
            throw HerdrSocketError.rpcError(code: code, message: msg)
        }

        return object
    }
}
