import Foundation
#if os(macOS) && canImport(AppKit)
import AppKit
#endif

/// Rex 中的一个 tab（Rex 里叫 window）
public struct RexTab: Hashable, Sendable {
    public let sessionId: String
    public let windowId: String

    public init(sessionId: String, windowId: String) {
        self.sessionId = sessionId
        self.windowId = windowId
    }
}

/// 会话终端打开入口的呈现模式（Mac 与 iOS 共用决策结果）
public enum SessionTerminalEntry: Equatable, Sendable {
    /// 在 Rex 中打开会话
    case rex
    /// 在系统终端（Terminal）中打开会话
    case terminal

    /// 会话终端入口（Rex 与系统终端共用）的统一 SF Symbol 图标名
    public static let symbolName = "terminal"

    /// 打开入口的菜单 / 按钮文案（唯一数据源）
    public var openTitle: String {
        switch self {
        case .rex: return L("在 Rex 中打开", "Open in Rex")
        case .terminal: return L("在终端中打开", "Open in Terminal")
        }
    }

    /// 目标运行平台（决定未安装 Rex 时是否降级到系统终端）
    public enum Platform: Equatable, Sendable {
        case macOS
        case iOS
    }

    /// 按平台与 Rex 安装状态决定唯一显示的会话入口：
    /// - 有 Rex：Mac 与 iOS 均仅显示 Rex 入口
    /// - 无 Rex：Mac 显示系统终端入口，iOS 不显示（返回 nil）
    public static func resolve(isRexInstalled: Bool, platform: Platform) -> SessionTerminalEntry? {
        if isRexInstalled { return .rex }
        switch platform {
        case .macOS: return .terminal
        case .iOS: return nil
        }
    }
}

/// 在 Rex 中打开 herdr 终端：先复用已有 session / tab，都不存在才新建
public enum RexLauncher {
    /// Rex 的 bundle id，用于检测是否安装
    public static let bundleIdentifier = "com.superlogical.rex"
    /// Rex 在标准应用目录中的 App 包名（供无 AppKit 的服务端探测安装状态）
    public static let appBundleName = "Rex.app"
    /// Rex CLI 在 App 包内的相对路径（不在 PATH 中）
    static let cliRelativePath = "Contents/Helpers/Rex Server.rex/Contents/MacOS/rex"
    /// Rex session 名前缀
    static let sessionLabelPrefix = "\(L10n.appName) · "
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

    /// 在给定应用目录中探测已安装且包含可执行 CLI 的 Rex.app；未命中时可检查兜底路径（兼容非标准安装目录与 Linux 纯 Foundation 编译）
    public static func detectInstalledAppURL(
        searchDirectories: [URL],
        fallbackAppURL: URL? = nil,
        fileManager: FileManager = .default
    ) -> URL? {
        for directory in searchDirectories {
            let candidate = directory.appendingPathComponent(appBundleName, isDirectory: true)
            if cliPath(appURL: candidate, fileManager: fileManager) != nil {
                return candidate
            }
        }
        if let fallbackAppURL, cliPath(appURL: fallbackAppURL, fileManager: fileManager) != nil {
            return fallbackAppURL
        }
        return nil
    }

    /// 检测当前宿主机是否安装了可用 Rex（macOS 先查 `/Applications` 与 `~/Applications`，再用 NSWorkspace 按 bundle id 兜底；其余平台返回 false）
    public static func isInstalledOnHost(fileManager: FileManager = .default) -> Bool {
        #if os(macOS)
        let directories = [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true),
        ]
        #if canImport(AppKit)
        let fallbackURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier)
        #else
        let fallbackURL: URL? = nil
        #endif
        return detectInstalledAppURL(
            searchDirectories: directories,
            fallbackAppURL: fallbackURL,
            fileManager: fileManager
        ) != nil
        #else
        return false
        #endif
    }

    public static func sessionLabel(botName: String) -> String {
        sessionLabelPrefix + botName
    }

    static func newSessionArguments(label: String, tabName: String, command: [String]) -> [String] {
        ["new", label, "--window", tabName, "--shell=none", "--json", "--"] + command
    }

    static func windowListArguments(sessionId: String) -> [String] {
        ["window", "ls", "-s", sessionId, "--json"]
    }

    static func newWindowArguments(sessionId: String, tabName: String, command: [String]) -> [String] {
        ["window", "new", "-s", sessionId, tabName, "--shell=none", "--json", "--"] + command
    }

    static func focusArguments(_ tab: RexTab) -> [String] {
        ["focus", "-s", tab.sessionId, tab.windowId]
    }

    static func selectArguments(clientId: String, tab: RexTab) -> [String] {
        ["-C", clientId, "do", "session.select", "session_id=\(tab.sessionId)", "window_id=\(tab.windowId)"]
    }

    /// 两层去重打开 tab：session 先按记录的 id、再按 label 精确匹配复用；tab 按名称复用并 focus；都未命中才新建
    public static func openTab(
        sessionLabel: String,
        tabName: String,
        command: [String],
        recordedSessionId: String?,
        run: Runner
    ) async throws -> RexTab {
        let sessions = try decode(SessionList.self, from: try await run(["ls", "--json"])).sessions
        let existing = sessions.first { $0.sessionId == recordedSessionId } ?? sessions.first { $0.label == sessionLabel }
        guard let sessionId = existing?.sessionId else {
            let output = try await run(newSessionArguments(label: sessionLabel, tabName: tabName, command: command))
            let created = try decode(NewSessionOutput.self, from: output)
            guard let windowId = created.initialWindows.first?.windowId else { throw LaunchError.unexpectedOutput(output) }
            return RexTab(sessionId: created.sessionId, windowId: windowId)
        }
        let windows = try decode(WindowList.self, from: try await run(windowListArguments(sessionId: sessionId))).windows
        if let window = windows.first(where: { $0.label == tabName }) {
            let tab = RexTab(sessionId: sessionId, windowId: window.windowId)
            // focus 失败不影响后续 select 切换，忽略
            _ = try? await run(focusArguments(tab))
            return tab
        }
        let output = try await run(newWindowArguments(sessionId: sessionId, tabName: tabName, command: command))
        return RexTab(sessionId: sessionId, windowId: try decode(NewWindowOutput.self, from: output).windowId)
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

    private struct SessionList: Decodable {
        struct Session: Decodable {
            let sessionId: String
            let label: String?
        }
        let sessions: [Session]
    }

    private struct WindowList: Decodable {
        struct Window: Decodable {
            let windowId: String
            let label: String?
        }
        let windows: [Window]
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

/// 串行化同一 session 的打开请求（防连点重复创建），并记录各 session 名最近一次打开的 session id
public actor RexTabOpener {
    private var sessionIds: [String: String] = [:]
    /// 各 session 名最近一次打开请求，后来的请求排在它之后执行
    private var tails: [String: Task<RexTab, Error>] = [:]

    public init() {}

    public func openTab(
        sessionLabel: String,
        tabName: String,
        command: [String],
        run: @escaping RexLauncher.Runner
    ) async throws -> RexTab {
        let previous = tails[sessionLabel]
        let task = Task {
            _ = await previous?.result
            return try await open(sessionLabel: sessionLabel, tabName: tabName, command: command, run: run)
        }
        tails[sessionLabel] = task
        return try await task.value
    }

    private func open(sessionLabel: String, tabName: String, command: [String], run: RexLauncher.Runner) async throws -> RexTab {
        let tab = try await RexLauncher.openTab(
            sessionLabel: sessionLabel, tabName: tabName, command: command,
            recordedSessionId: sessionIds[sessionLabel], run: run
        )
        sessionIds[sessionLabel] = tab.sessionId
        return tab
    }
}
