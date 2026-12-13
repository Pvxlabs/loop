// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Loop",
    platforms: [.macOS("26.0"), .iOS(.v17)],
    products: [
        .executable(name: "Loop", targets: ["Loop"]),
        .library(name: "LoopCore", targets: ["LoopCore"]),
        .library(name: "LoopRemoteUI", targets: ["LoopRemoteUI"])
    ],
    dependencies: [
        .package(url: "https://github.com/gonzalezreal/swift-markdown-ui", exact: "2.4.1")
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
        .executableTarget(
            name: "Loop",
            dependencies: [
                "LoopCore",
                .product(name: "MarkdownUI", package: "swift-markdown-ui")
            ],
            path: "Sources/Loop"
        ),
        .testTarget(
            name: "LoopCoreTests",
            dependencies: ["LoopCore"],
            path: "Tests/LoopCoreTests"
        ),
        .testTarget(
            name: "LoopTests",
            dependencies: ["Loop", "LoopCore"],
            path: "Tests/LoopTests",
            resources: [.process("Fixtures")]
        )
    ]
)
