import Foundation

/// 客户端只读本地目录与配置辅助（服务端全量状态写入与原子持久化位于 Go `server/internal/store`）
public final class BotStore: @unchecked Sendable {
    /// 默认数据目录名
    private static let defaultRootFolderName = ".lulubot"
    /// 已停用的内置收件箱技能名（用于前端隐藏旧技能）
    public static let retiredInboxSkillName = "lulubot-inbox"
    /// 自定义数据目录的环境变量
    public static let homeEnvName = "LULUBOT_HOME"

    /// 数据根目录（默认 `~/.lulubot`，可由 `LULUBOT_HOME` 覆盖）
    public let rootURL: URL
    /// 运行时文件（socket、进程锁、MCP 令牌、活动文件）所在目录
    public let runDirURL: URL
    /// 日志目录
    public let logsDirURL: URL
    /// 跨 Bot 共享技能目录（`shared/skills`）
    public let sharedSkillsDirURL: URL

    private let fileManager: FileManager

    public init(rootURL: URL? = nil, fileManager: FileManager = .default) {
        self.fileManager = fileManager
        // LULUBOT_HOME 用于开发验收时隔离真实数据
        let envRoot = ProcessInfo.processInfo.environment[Self.homeEnvName].map { URL(fileURLWithPath: $0, isDirectory: true) }
        let resolvedRoot = rootURL
            ?? envRoot
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent(Self.defaultRootFolderName, isDirectory: true)
        self.rootURL = resolvedRoot
        self.runDirURL = resolvedRoot.appendingPathComponent("run", isDirectory: true)
        self.logsDirURL = resolvedRoot.appendingPathComponent("logs", isDirectory: true)
        self.sharedSkillsDirURL = resolvedRoot
            .appendingPathComponent("shared", isDirectory: true)
            .appendingPathComponent("skills", isDirectory: true)
    }

    /// 侧栏会话的显示顺序：按保存的顺序；没保存过的 Bot 按 Bot 列表顺序、群按创建顺序排在末尾
    public static func railOrder(bots: [Bot], groups: [BotGroup], saved: [String]) -> [String] {
        let rank = Dictionary(saved.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let ids = bots.map(\.id) + groups.map(\.id)
        return ids.enumerated()
            .map { index, id in (rank[id] ?? saved.count + index, id) }
            .sorted { $0.0 < $1.0 }
            .map(\.1)
    }

    // MARK: - 本地技能发现

    /// 列出共享技能目录下的所有技能
    public func listSharedSkills() -> [String] {
        listSubdirectories(in: sharedSkillsDirURL)
    }

    /// 用户级 Skills 目录：Claude Code 读取 ~/.claude/skills，其余 Agent 读取 ~/.agents/skills
    public static func userSkillsDir(for agent: ExternalAgent?) -> URL {
        let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        let relative = agent?.integration == .claudeCode ? ".claude/skills" : ".agents/skills"
        return home.appendingPathComponent(relative, isDirectory: true)
    }

    /// 聚合用户级、LuluBot 共享与当前 Bot 工作区下的可用 Skills（只列出该 Bot 的 Agent 实际能加载的目录）
    public func discoverAvailableSkills(for bot: Bot?, agent: ExternalAgent?) -> [String] {
        var dirs: [URL] = [Self.userSkillsDir(for: agent), sharedSkillsDirURL]
        if let bot, let agent {
            dirs.append(
                URL(fileURLWithPath: bot.workspacePath, isDirectory: true)
                    .appendingPathComponent(agent.integration.skillsRelativePath, isDirectory: true)
            )
        }
        return Array(Set(dirs.flatMap(listSubdirectories))).sorted()
    }

    private func listSubdirectories(in directory: URL) -> [String] {
        // 根目录本身可能是（多层）软链，不先解析会枚举失败而返回空
        guard let items = try? fileManager.contentsOfDirectory(
            at: directory.resolvingSymlinksInPath(),
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return items
            .filter {
                var isDir: ObjCBool = false
                return fileManager.fileExists(atPath: $0.path, isDirectory: &isDir) && isDir.boolValue
            }
            .map(\.lastPathComponent)
            .sorted()
    }
}
