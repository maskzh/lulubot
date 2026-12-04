import Foundation
import LuluBotCore

/// 远程客户端的配对与令牌：`lulubot-server pair` 生成一次性配对码，客户端用它换取长期令牌，之后凭令牌连接。
/// 数据存于 `~/.lulubot/server/auth.json`（权限 0600），本机 unix socket 连接不需要令牌
public struct ServerAuth: Sendable {
    /// 配对码有效期（秒）
    public static let pairingCodeLifetime: TimeInterval = 600
    /// 配对码长度
    static let pairingCodeLength = 8
    /// 配对码字符集（去掉易混淆的 0/O、1/I/L）
    private static let pairingAlphabet = Array("ABCDEFGHJKMNPQRSTUVWXYZ23456789")
    /// 令牌随机字节数
    private static let tokenByteCount = 32

    public struct Token: Codable, Equatable, Sendable {
        public let id: String
        public let name: String
        let secret: String
        public let createdAt: Date
    }

    struct State: Codable {
        var tokens: [Token] = []
        var pairingCode: String?
        var pairingExpiresAt: Date?
    }

    let fileURL: URL

    public init(store: BotStore) {
        fileURL = store.rootURL.appendingPathComponent("server/auth.json")
    }

    /// 生成新的配对码（替换旧的），有效期内只能用一次
    public func createPairingCode(now: Date = Date()) throws -> String {
        var generator = SystemRandomNumberGenerator()
        let code = String((0..<Self.pairingCodeLength).map { _ in Self.pairingAlphabet.randomElement(using: &generator)! })
        var state = load()
        state.pairingCode = code
        state.pairingExpiresAt = now.addingTimeInterval(Self.pairingCodeLifetime)
        try save(state)
        return code
    }

    /// 用配对码换取令牌；配对码错误或已过期时返回 nil
    func redeem(code: String, deviceName: String, now: Date = Date()) -> String? {
        var state = load()
        guard let expected = state.pairingCode, let expiresAt = state.pairingExpiresAt, now < expiresAt,
              expected == code.uppercased().filter({ !$0.isWhitespace && $0 != "-" }) else { return nil }
        var generator = SystemRandomNumberGenerator()
        let bytes = (0..<Self.tokenByteCount).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        let secret = Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        let name = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        state.tokens.append(Token(id: String(UUID().uuidString.prefix(8)).lowercased(), name: name.isEmpty ? "unnamed" : name, secret: secret, createdAt: now))
        state.pairingCode = nil
        state.pairingExpiresAt = nil
        guard (try? save(state)) != nil else { return nil }
        return secret
    }

    func isValid(token: String) -> Bool {
        !token.isEmpty && load().tokens.contains { $0.secret == token }
    }

    public var tokens: [Token] { load().tokens }

    /// 吊销令牌（`all` 吊销全部），返回吊销的个数
    public func revoke(id: String) throws -> Int {
        var state = load()
        let before = state.tokens.count
        state.tokens.removeAll { id == "all" || $0.id == id }
        try save(state)
        return before - state.tokens.count
    }

    private func load() -> State {
        guard let data = try? Data(contentsOf: fileURL) else { return State() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(State.self, from: data)) ?? State()
    }

    private func save(_ state: State) throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(state).write(to: fileURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }
}
