import Foundation
import Testing

@Suite("设计令牌用法")
struct DesignTokenUsageTests {
    /// 仓库根目录（本文件位于 Tests/LuluBotCoreTests/）
    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    /// 需要检查的界面源码目录
    private static let uiDirectories = ["Sources/LuluBotDesign", "Sources/LuluBot", "Apps/iOS"]
    /// 唯一允许换算平台倍率的文件
    private static let tokenFile = "Sources/LuluBotDesign/DesignTokens.swift"

    @Test("平台倍率只在 DesignTokens.swift 换算，组件只引用具名令牌")
    func platformScaleOnlyInTokens() throws {
        var offenders: [String] = []
        for directory in Self.uiDirectories {
            let base = Self.repoRoot.appendingPathComponent(directory)
            guard let files = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in files where url.pathExtension == "swift" {
                let relative = String(url.path.dropFirst(Self.repoRoot.path.count + 1))
                guard relative != Self.tokenFile else { continue }
                let lines = try String(contentsOf: url, encoding: .utf8).components(separatedBy: .newlines)
                for (index, line) in lines.enumerated()
                where line.contains("platformScale") && !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                    offenders.append("\(relative):\(index + 1)")
                }
            }
        }
        #expect(offenders.isEmpty, "组件里不要直接用平台倍率，改用 DS 令牌：\(offenders)")
    }
}
