// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "BotDock",
    platforms: [
        .macOS(.v26)
    ],
    products: [
        .library(
            name: "BotDockCore",
            targets: ["BotDockCore"]
        ),
        .executable(
            name: "BotDockApp",
            targets: ["BotDockApp"]
        )
    ],
    targets: [
        .target(
            name: "BotDockCore",
            path: "Sources/BotDockCore"
        ),
        .executableTarget(
            name: "BotDockApp",
            dependencies: ["BotDockCore"],
            path: "Sources/BotDockApp"
        ),
        .testTarget(
            name: "BotDockCoreTests",
            dependencies: ["BotDockCore"],
            path: "Tests/BotDockCoreTests"
        )
    ]
)
