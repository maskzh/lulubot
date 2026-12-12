// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "LuluBot",
    platforms: [
        .macOS(.v26),
        .iOS(.v26)
    ],
    products: [
        .library(
            name: "LuluBotCore",
            targets: ["LuluBotCore"]
        ),
        .library(
            name: "LuluBotIM",
            targets: ["LuluBotIM"]
        ),
        .library(
            name: "LuluBotKit",
            targets: ["LuluBotKit"]
        ),
        // Mac 与 iOS 客户端共用的引擎状态镜像与连接会话
        .library(
            name: "LuluBotClient",
            targets: ["LuluBotClient"]
        ),
        // Mac 与 iOS 共用的一套设计规范（SwiftUI）
        .library(
            name: "LuluBotDesign",
            targets: ["LuluBotDesign"]
        ),
        .library(
            name: "LuluBotServer",
            targets: ["LuluBotServer"]
        ),
        .executable(
            name: "lulubot-server",
            targets: ["LuluBotServerMain"]
        ),
        .executable(
            name: "LuluBot",
            targets: ["LuluBot"]
        ),
        .executable(
            name: "lulubot-mcp",
            targets: ["LuluBotMCP"]
        ),
        // 命令行客户端：macOS 文件系统不区分大小写，产物名避开 App 的 LuluBot，打包时改名为 Contents/Helpers/lulubot
        .executable(
            name: "lulubot-cli",
            targets: ["LuluBotCLI"]
        ),
        .executable(
            name: "lulubot-menubar",
            targets: ["LuluBotMenuBar"]
        )
    ],
    dependencies: [
        .package(url: "https://github.com/swiftlang/swift-markdown.git", from: "0.9.0"),
        // 跨平台网络：unix socket 与远程 WebSocket（替代仅限 Apple 的 Network.framework）
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.99.0"),
        // Apple 平台上的 TLS（wss://）：走 Network.framework 与系统证书信任，不引入 BoringSSL
        .package(url: "https://github.com/apple/swift-nio-transport-services.git", from: "1.25.0"),
        // 锁定 A2UI 官方 Swift 渲染器 v0.13.0+swift 对应提交
        .package(url: "https://github.com/a2ui-project/a2ui.git", revision: "f30d0c1bf36cdb69e6ed3ed412c17737b7b8575f"),
        // 回复正文的原生 Markdown 渲染（AppKit / UIKit 共用）
        .package(url: "https://github.com/Lakr233/MarkdownView", from: "4.1.0"),
        // 正文选择（菜单「选择文本」）：复用 MarkdownView 底层 Litext 的文字选择能力
        .package(url: "https://github.com/Lakr233/Litext", from: "3.7.0")
    ],
    targets: [
        .target(
            name: "LuluBotCore",
            dependencies: [
                .product(name: "Markdown", package: "swift-markdown"),
                // 官方 A2UICore 依赖 Combine，只在 Apple 平台引入（Linux 上卡片只做基础校验）
                .product(name: "A2UISwiftCore", package: "a2ui", condition: .when(platforms: [.macOS, .iOS])),
                .product(name: "BasicCatalog", package: "a2ui", condition: .when(platforms: [.macOS, .iOS]))
            ],
            path: "Sources/LuluBotCore"
        ),
        .target(
            name: "LuluBotIM",
            dependencies: ["LuluBotCore"],
            path: "Sources/LuluBotIM"
        ),
        .target(
            name: "LuluBotKit",
            dependencies: [
                "LuluBotCore",
                "LuluBotIM",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOWebSocket", package: "swift-nio"),
                .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
                .product(name: "NIOFoundationCompat", package: "swift-nio"),
                .product(name: "NIOTransportServices", package: "swift-nio-transport-services", condition: .when(platforms: [.macOS, .iOS]))
            ],
            path: "Sources/LuluBotKit"
        ),
        .target(
            name: "LuluBotClient",
            dependencies: ["LuluBotCore", "LuluBotIM", "LuluBotKit"],
            path: "Sources/LuluBotClient"
        ),
        .target(
            name: "LuluBotDesign",
            dependencies: [
                "LuluBotCore",
                "LuluBotKit",
                "LuluBotClient",
                // 对话里的 A2UI 交互卡片两端共用同一套渲染
                .product(name: "A2UISwiftUI", package: "a2ui"),
                .product(name: "BasicCatalogSwiftUI", package: "a2ui"),
                // 回复正文两端共用的原生 Markdown 视图（只引这一个产品）
                .product(name: "MarkdownView", package: "MarkdownView"),
                // 菜单「选择文本」直接使用正文视图底层 Litext 的文字选择
                .product(name: "Litext", package: "Litext")
            ],
            path: "Sources/LuluBotDesign"
        ),
        .target(
            name: "LuluBotServer",
            dependencies: [
                "LuluBotCore",
                "LuluBotIM",
                "LuluBotKit",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOWebSocket", package: "swift-nio")
            ],
            path: "Sources/LuluBotServer"
        ),
        .executableTarget(
            name: "LuluBotServerMain",
            dependencies: ["LuluBotCore", "LuluBotKit", "LuluBotServer"],
            path: "Sources/LuluBotServerMain"
        ),
        .target(
            name: "LuluBotMenuBarKit",
            dependencies: ["LuluBotCore"],
            path: "Sources/LuluBotMenuBarKit"
        ),
        .executableTarget(
            name: "LuluBot",
            dependencies: [
                "LuluBotCore",
                "LuluBotIM",
                "LuluBotKit",
                "LuluBotClient",
                "LuluBotDesign",
                "LuluBotMenuBarKit",
                .product(name: "A2UISwiftUI", package: "a2ui"),
                .product(name: "BasicCatalogSwiftUI", package: "a2ui")
            ],
            path: "Sources/LuluBot"
        ),
        .executableTarget(
            name: "LuluBotCLI",
            dependencies: ["LuluBotCore", "LuluBotKit"],
            path: "Sources/LuluBotCLI"
        ),
        .executableTarget(
            name: "LuluBotMCP",
            dependencies: ["LuluBotCore", "LuluBotKit"],
            path: "Sources/LuluBotMCP"
        ),
        .executableTarget(
            name: "LuluBotMenuBar",
            dependencies: ["LuluBotCore", "LuluBotMenuBarKit"],
            path: "Sources/LuluBotMenuBar"
        ),
        .testTarget(
            name: "LuluBotCoreTests",
            dependencies: ["LuluBotCore", .product(name: "BasicCatalog", package: "a2ui")],
            path: "Tests/LuluBotCoreTests"
        ),
        .testTarget(
            name: "LuluBotIMTests",
            dependencies: ["LuluBotIM", "LuluBotCore"],
            path: "Tests/LuluBotIMTests"
        ),
        .testTarget(
            name: "LuluBotClientTests",
            dependencies: [
                "LuluBotClient",
                "LuluBotKit",
                "LuluBotCore",
                "LuluBotDesign",
                .target(name: "LuluBotMenuBarKit", condition: .when(platforms: [.macOS])),
                // 气泡原生排版测试直接读 Litext 的行信息
                .product(name: "Litext", package: "Litext")
            ],
            path: "Tests/LuluBotClientTests"
        ),
        .testTarget(
            name: "LuluBotServerTests",
            dependencies: ["LuluBotServer", "LuluBotKit", "LuluBotCore"],
            path: "Tests/LuluBotServerTests"
        )
    ]
)
