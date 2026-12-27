// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "InferBar",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "InferBarCore", targets: ["InferBarCore"]),
        .executable(name: "InferBar", targets: ["InferBar"])
    ],
    targets: [
        .target(
            name: "InferBarCore",
            path: "Sources/InferBarCore",
            linkerSettings: [
                .linkedFramework("AppKit")
            ]
        ),
        .executableTarget(
            name: "InferBar",
            dependencies: ["InferBarCore"],
            path: "Sources/InferBar"
        ),
        .testTarget(
            name: "InferBarTests",
            dependencies: ["InferBarCore"],
            path: "Tests/InferBarTests"
        )
    ]
)
