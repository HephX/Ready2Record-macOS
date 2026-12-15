// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Ready2Record",
    platforms: [.macOS("14.2")],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.0")
    ],
    targets: [
        .executableTarget(
            name: "Ready2Record",
            dependencies: [
                .product(name: "Sparkle", package: "Sparkle")
            ],
            path: "Sources/Ready2Record",
            // SwiftUI's VideoPlayer resolves its native player class from AVKit at runtime.
            linkerSettings: [.linkedFramework("AVKit")]
        ),
        .testTarget(name: "Ready2RecordTests", dependencies: ["Ready2Record"], path: "Tests")
    ]
)
