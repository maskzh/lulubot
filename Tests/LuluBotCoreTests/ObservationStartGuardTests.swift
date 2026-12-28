import Foundation
import Testing

@Suite("观察链单次注册守卫")
struct ObservationStartGuardTests {
    /// 仓库根目录（本文件位于 Tests/LuluBotCoreTests/）
    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    /// 需要检查生命周期的 Mac UI 源码目录
    private static let scanDirectory = "Sources/LuluBot/UI"
    /// `viewDidAppear` 重写声明
    private static let viewDidAppearPattern = #"override\s+func\s+viewDidAppear\s*\(\s*\)"#
    /// 启动观察链的 `observe*` 方法调用
    private static let observeCallPattern = #"(?<![A-Za-z0-9_.])observe[A-Z]\w*\s*\("#

    /// 提取文件中所有 `viewDidAppear` 方法体
    private static func viewDidAppearBodies(in source: String) -> [String] {
        let regex = try! NSRegularExpression(pattern: viewDidAppearPattern)
        let nsSource = source as NSString
        var bodies: [String] = []
        for match in regex.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
            let afterDecl = match.range.upperBound
            guard let openRange = source.range(of: "{", range: Range(NSRange(location: afterDecl, length: nsSource.length - afterDecl), in: source)!) else { continue }
            var depth = 0
            var index = openRange.lowerBound
            var end: String.Index?
            while index < source.endIndex {
                let char = source[index]
                if char == "{" { depth += 1 }
                if char == "}" {
                    depth -= 1
                    if depth == 0 {
                        end = source.index(after: index)
                        break
                    }
                }
                index = source.index(after: index)
            }
            if let end { bodies.append(String(source[openRange.lowerBound..<end])) }
        }
        return bodies
    }

    @Test("viewDidAppear 启动的观察链必须用 hasStartedObserving 守卫只注册一次")
    func observeChainsStartOnce() throws {
        let base = Self.repoRoot.appendingPathComponent(Self.scanDirectory)
        let files = try FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        let observeRegex = try NSRegularExpression(pattern: Self.observeCallPattern)
        var offenders: [String] = []
        var checkedStarts = 0
        for url in files {
            let source = try String(contentsOf: url, encoding: .utf8)
            for body in Self.viewDidAppearBodies(in: source) {
                let range = NSRange(body.startIndex..., in: body)
                guard observeRegex.firstMatch(in: body, range: range) != nil else { continue }
                checkedStarts += 1
                if !body.contains("hasStartedObserving") {
                    offenders.append(url.lastPathComponent)
                }
            }
        }
        #expect(checkedStarts > 0, "应至少检查到一处 viewDidAppear 观察链启动")
        #expect(offenders.isEmpty, "viewDidAppear 重复触发会叠加观察链，须用 hasStartedObserving 守卫：\(offenders)")
    }
}
