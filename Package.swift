// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "InferBar",
    platforms: [
        .macOS(.v14)
    ],
    targets: [
        .executableTarget(
            name: "InferBar",
            path: "Sources/InferBar",
            linkerSettings: [
                .linkedFramework("AppKit")
            ]
        )
    ]
)
