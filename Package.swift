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
        .library(
            name: "LuluBotIM",
            targets: ["LuluBotIM"]
        ),
        .executable(
            name: "LuluBot",
            targets: ["LuluBot"]
        ),
        .executable(
            name: "lulubot-mcp",
            targets: ["LuluBotMCP"]
        ),
        .executable(
            name: "lulubot-menubar",
            targets: ["LuluBotMenuBar"]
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
        .target(
            name: "LuluBotIM",
            dependencies: ["LuluBotCore"],
            path: "Sources/LuluBotIM"
        ),
        .executableTarget(
            name: "LuluBot",
            dependencies: ["LuluBotCore", "LuluBotIM"],
            path: "Sources/LuluBot"
        ),
        .executableTarget(
            name: "LuluBotMCP",
            dependencies: ["LuluBotCore"],
            path: "Sources/LuluBotMCP"
        ),
        .executableTarget(
            name: "LuluBotMenuBar",
            dependencies: ["LuluBotCore"],
            path: "Sources/LuluBotMenuBar"
        ),
        .testTarget(
            name: "LuluBotCoreTests",
            dependencies: ["LuluBotCore"],
            path: "Tests/LuluBotCoreTests"
        ),
        .testTarget(
            name: "LuluBotIMTests",
            dependencies: ["LuluBotIM", "LuluBotCore"],
            path: "Tests/LuluBotIMTests"
        )
    ]
)
