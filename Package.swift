// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "AgentBot",
    platforms: [
        .macOS(.v26)
    ],
    products: [
        .library(
            name: "AgentBotCore",
            targets: ["AgentBotCore"]
        ),
        .executable(
            name: "AgentBotApp",
            targets: ["AgentBotApp"]
        ),
        .executable(
            name: "agentbot-mcp",
            targets: ["AgentBotMCP"]
        )
    ],
    targets: [
        .target(
            name: "AgentBotCore",
            path: "Sources/AgentBotCore"
        ),
        .executableTarget(
            name: "AgentBotApp",
            dependencies: ["AgentBotCore"],
            path: "Sources/AgentBotApp"
        ),
        .executableTarget(
            name: "AgentBotMCP",
            dependencies: ["AgentBotCore"],
            path: "Sources/AgentBotMCP"
        ),
        .testTarget(
            name: "AgentBotCoreTests",
            dependencies: ["AgentBotCore"],
            path: "Tests/AgentBotCoreTests"
        )
    ]
)
