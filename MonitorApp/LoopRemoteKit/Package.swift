// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "LoopRemoteKit",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "LoopCore", targets: ["LoopCore"]),
        .library(name: "LoopRemoteUI", targets: ["LoopRemoteUI"])
    ],
    targets: [
        .target(
            name: "LoopCore",
            path: "Sources/LoopCore"
        ),
        .target(
            name: "LoopRemoteUI",
            dependencies: ["LoopCore"],
            path: "Sources/LoopRemoteUI"
        ),
        .testTarget(
            name: "LoopCoreTests",
            dependencies: ["LoopCore"],
            path: "Tests/LoopCoreTests"
        )
    ]
)
