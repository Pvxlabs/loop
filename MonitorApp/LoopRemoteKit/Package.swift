// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LoopRemoteKit",
    platforms: [.macOS("26.0"), .iOS("26.0")],
    products: [
        .library(name: "LoopCore", targets: ["LoopCore"]),
        .library(name: "LoopRemoteUI", targets: ["LoopRemoteUI"])
    ],
    targets: [
        .target(
            name: "LoopCore",
            path: "Sources/LoopCore",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "LoopRemoteUI",
            dependencies: ["LoopCore"],
            path: "Sources/LoopRemoteUI",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "LoopCoreTests",
            dependencies: ["LoopCore"],
            path: "Tests/LoopCoreTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
