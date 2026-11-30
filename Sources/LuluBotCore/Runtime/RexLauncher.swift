import Foundation

/// Rex 中新开的一个 tab（Rex 里叫 window）
public struct RexTab: Equatable, Sendable {
    public let sessionId: String
    public let windowId: String

    public init(sessionId: String, windowId: String) {
        self.sessionId = sessionId
        self.windowId = windowId
    }
}

/// 在 Rex 中打开 herdr 终端：每次直接新建 session + tab，是否复用同名 session 由 Rex 决定
public enum RexLauncher {
    /// Rex 的 bundle id，用于检测是否安装
    public static let bundleIdentifier = "com.superlogical.rex"
    /// Rex CLI 在 App 包内的相对路径（不在 PATH 中）
    static let cliRelativePath = "Contents/Helpers/Rex Server.rex/Contents/MacOS/rex"
    /// Rex session 名前缀
    static let sessionLabelPrefix = "LuluBot · "
    /// 单次 Rex CLI 调用的超时（秒），超时视为失败并回退到终端
    public static let commandTimeout: TimeInterval = 10

    /// 执行一次 Rex CLI（参数不含可执行文件），非 0 退出或超时抛错
    public typealias Runner = @Sendable ([String]) async throws -> String

    public enum LaunchError: Error {
        case unexpectedOutput(String)
    }

    public static func cliPath(appURL: URL?, fileManager: FileManager = .default) -> String? {
        guard let path = appURL?.appendingPathComponent(cliRelativePath).path,
              fileManager.isExecutableFile(atPath: path) else { return nil }
        return path
    }

    public static func sessionLabel(botName: String) -> String {
        sessionLabelPrefix + botName
    }

    static func newSessionArguments(label: String, tabName: String, command: [String]) -> [String] {
        ["new", label, "--window", tabName, "--shell=none", "--json", "--"] + command
    }

    static func selectArguments(clientId: String, tab: RexTab) -> [String] {
        ["-C", clientId, "do", "session.select", "session_id=\(tab.sessionId)", "window_id=\(tab.windowId)"]
    }

    /// 每次直接新建 session + tab（是否复用同名 session 由 Rex 自己决定），返回新 tab
    public static func openTab(
        sessionLabel: String,
        tabName: String,
        command: [String],
        run: Runner
    ) async throws -> RexTab {
        let output = try await run(newSessionArguments(label: sessionLabel, tabName: tabName, command: command))
        let created = try decode(NewSessionOutput.self, from: output)
        guard let windowId = created.initialWindows.first?.windowId else { throw LaunchError.unexpectedOutput(output) }
        return RexTab(sessionId: created.sessionId, windowId: windowId)
    }

    /// 让 Rex App 切到该 tab（依赖 Rex 的 Remote Control，未开启时返回 false）
    public static func select(_ tab: RexTab, run: Runner) async -> Bool {
        guard let output = try? await run(["client", "ls", "--json"]),
              let clients = try? decode(ClientList.self, from: output),
              let app = clients.clients.first(where: { $0.info?.kind == "app" }) else { return false }
        return (try? await run(selectArguments(clientId: app.clientId, tab: tab))) != nil
    }

    private static func decode<T: Decodable>(_ type: T.Type, from output: String) throws -> T {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        do {
            return try decoder.decode(type, from: Data(output.utf8))
        } catch {
            throw LaunchError.unexpectedOutput(output)
        }
    }

    private struct NewWindowOutput: Decodable {
        let windowId: String
    }

    private struct NewSessionOutput: Decodable {
        let sessionId: String
        let initialWindows: [NewWindowOutput]
    }

    private struct ClientList: Decodable {
        struct Client: Decodable {
            struct Info: Decodable {
                let kind: String?
            }
            let clientId: String
            let info: Info?
        }
        let clients: [Client]
    }
}
