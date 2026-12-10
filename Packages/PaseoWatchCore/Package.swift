// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PaseoWatchCore",
    platforms: [.iOS(.v17), .watchOS(.v10), .macOS(.v14)],
    products: [.library(name: "PaseoWatchCore", targets: ["PaseoWatchCore"])],
    targets: [
        .target(name: "PaseoWatchCore"),
        .testTarget(
            name: "PaseoWatchCoreTests",
            dependencies: ["PaseoWatchCore"],
            resources: [.process("Fixtures")]
        ),
    ]
)
