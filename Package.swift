// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DesktopAssistant",
    platforms: [.macOS(.v15)],
    targets: [
        .target(name: "AssistantCore"),
        .executableTarget(name: "DesktopAssistant", dependencies: ["AssistantCore"]),
        .testTarget(name: "AssistantCoreTests", dependencies: ["AssistantCore"]),
    ]
)
