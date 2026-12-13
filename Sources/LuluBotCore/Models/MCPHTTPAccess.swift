import Foundation

/// lulubot MCP 的本机 HTTP 入口：所有 Bot 会话共用 server 内的同一个服务，不再每个会话起一个 lulubot-mcp 进程
public struct MCPHTTPAccess: Sendable, Equatable {
    /// 默认端口（远程访问端口的下一个）
    public static let defaultPort = 7789
    /// 请求路径前缀，后接 Bot id
    public static let pathPrefix = "/mcp/"
    /// 请求头：发起调用的会话终端名（见 Bot.sessionKeyEnvName），server 据此区分主会话与定时任务后台会话
    public static let sessionHeaderName = "X-LuluBot-Session"
    /// 访问令牌文件名（存于数据目录的 run/，仅当前用户可读）
    static let tokenFileName = "mcp-token"
    /// 令牌的随机字节数
    static let tokenByteCount = 32

    public let port: Int
    public let token: String

    public init(port: Int, token: String) {
        self.port = port
        self.token = token
    }

    public func url(botId: String) -> String {
        "http://127.0.0.1:\(port)\(Self.pathPrefix)\(botId)"
    }

    /// 请求头里的鉴权值：本机端口任何进程都能访问，靠令牌挡住非 Lulu Bot 写入的调用方
    public var authorization: String { "Bearer \(token)" }

    /// 读取运行时目录里的访问令牌，没有时生成（跨 server 重启保持不变，已写入工作区的配置才一直有效）
    public static func loadOrCreateToken(in root: URL, fileManager: FileManager = .default) throws -> String {
        let url = root.appendingPathComponent(tokenFileName)
        if let existing = try? String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), !existing.isEmpty {
            return existing
        }
        var generator = SystemRandomNumberGenerator()
        let token = (0..<tokenByteCount).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max, using: &generator)) }.joined()
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(token.utf8).write(to: url, options: .atomic)
        try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return token
    }
}
