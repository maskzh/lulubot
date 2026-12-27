import Foundation
import Testing

@Suite("会话术语守卫")
struct SessionTerminologyGuardTests {
    /// 仓库根目录（本文件位于 Tests/LuluBotCoreTests/）
    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    /// 需要扫描用户可见文案的源码目录
    private static let scanDirectories = ["Sources", "Apps/iOS"]
    /// 匹配 `L("中文", "English")` 双语文案调用（允许跨行）
    private static let localizedStringPattern = #"(?<![A-Za-z0-9_])L\(\s*"((?:[^"\\]|\\.)*)"\s*,\s*"((?:[^"\\]|\\.)*)""#
    /// 英文中禁止出现的独立词 `Topic` / `Topics`（忽略大小写由调用方判断）
    private static let forbiddenEnglishTopicPattern = #"\bTopics?\b"#

    /// 一条扫描到的双语文案
    private struct Entry {
        let relativePath: String
        let line: Int
        let chinese: String
        let english: String
    }

    /// 枚举扫描目录下所有 Swift 源码文件
    private static func swiftFiles() -> [(relativePath: String, url: URL)] {
        var result: [(String, URL)] = []
        for directory in Self.scanDirectories {
            let base = Self.repoRoot.appendingPathComponent(directory)
            guard let files = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in files where url.pathExtension == "swift" {
                let relative = String(url.path.dropFirst(Self.repoRoot.path.count + 1))
                result.append((relative, url))
            }
        }
        return result
    }

    /// 扫描全部 `L("…", "…")` 文案
    private static func localizedStrings() throws -> [Entry] {
        let regex = try NSRegularExpression(pattern: Self.localizedStringPattern, options: [.dotMatchesLineSeparators])
        var entries: [Entry] = []
        for (relative, url) in Self.swiftFiles() {
            let source = try String(contentsOf: url, encoding: .utf8)
            let nsSource = source as NSString
            for match in regex.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
                let chinese = nsSource.substring(with: match.range(at: 1))
                let english = nsSource.substring(with: match.range(at: 2))
                let line = nsSource.substring(to: match.range.location).reduce(1) { $0 + ($1 == "\n" ? 1 : 0) }
                entries.append(Entry(relativePath: relative, line: line, chinese: chinese, english: english))
            }
        }
        return entries
    }

    @Test("L 文案中文不再出现「话题」")
    func chineseCopyAvoidsTopicTerm() throws {
        let entries = try Self.localizedStrings()
        #expect(!entries.isEmpty, "未扫描到任何 L 文案，请检查扫描路径与正则")
        let offenders = entries
            .filter { $0.chinese.contains("话题") }
            .map { "\($0.relativePath):\($0.line): \($0.chinese)" }
        #expect(offenders.isEmpty, "界面文案请使用「会话」而非「话题」：\(offenders)")
    }

    @Test("L 文案英文不再出现独立词 Topic / Topics")
    func englishCopyAvoidsTopicTerm() throws {
        let entries = try Self.localizedStrings()
        #expect(!entries.isEmpty, "未扫描到任何 L 文案，请检查扫描路径与正则")
        let regex = try NSRegularExpression(pattern: Self.forbiddenEnglishTopicPattern, options: [.caseInsensitive])
        let offenders = entries
            .filter { entry in
                let range = NSRange(entry.english.startIndex..., in: entry.english)
                return regex.firstMatch(in: entry.english, range: range) != nil
            }
            .map { "\($0.relativePath):\($0.line): \($0.english)" }
        #expect(offenders.isEmpty, "英文文案请使用 Session 而非 Topic：\(offenders)")
    }
}
