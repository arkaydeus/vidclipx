// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "VidClipXCore",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "VidClipXCore", targets: ["VidClipXCore"]),
    ],
    targets: [
        .target(
            name: "VidClipXCore",
            resources: [.copy("Resources/tools.json")]
        ),
        .testTarget(
            name: "VidClipXCoreTests",
            dependencies: ["VidClipXCore"]
        ),
    ]
)
