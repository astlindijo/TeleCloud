// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "TeleCloud",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "TeleCloudCore", targets: ["TeleCloudCore"]),
        .library(name: "TelegramKit", targets: ["TelegramKit"])
    ],
    targets: [
        .target(name: "TelegramKit"),
        .target(name: "TeleCloudCore", dependencies: ["TelegramKit"], linkerSettings: [.linkedLibrary("sqlite3")]),
        .testTarget(name: "TeleCloudCoreTests", dependencies: ["TeleCloudCore", "TelegramKit"], path: "Tests/TeleCloudCoreTests")
    ]
)
