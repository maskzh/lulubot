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
    targets: [
        .target(
            name: "LuluBotCore",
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
