// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "LuluBot",
    platforms: [
        .macOS(.v26)
    ],
    products: [
        .library(
            name: "LuluBotCore",
            targets: ["LuluBotCore"]
        ),
        .executable(
            name: "LuluBotApp",
            targets: ["LuluBotApp"]
        ),
        .executable(
            name: "lulubot-mcp",
            targets: ["LuluBotMCP"]
        )
    ],
    dependencies: [
        .package(url: "https://github.com/swiftlang/swift-markdown.git", from: "0.9.0")
    ],
    targets: [
        .target(
            name: "LuluBotCore",
            dependencies: [.product(name: "Markdown", package: "swift-markdown")],
            path: "Sources/LuluBotCore"
        ),
        .executableTarget(
            name: "LuluBotApp",
            dependencies: ["LuluBotCore"],
            path: "Sources/LuluBotApp"
        ),
        .executableTarget(
            name: "LuluBotMCP",
            dependencies: ["LuluBotCore"],
            path: "Sources/LuluBotMCP"
        ),
        .testTarget(
            name: "LuluBotCoreTests",
            dependencies: ["LuluBotCore"],
            path: "Tests/LuluBotCoreTests"
        )
    ]
)
