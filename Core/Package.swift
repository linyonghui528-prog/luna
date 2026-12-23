// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "LunaMotionCore",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [
        .library(name: "LunaMotionCore", targets: ["LunaMotionCore"]),
    ],
    targets: [
        .target(
            name: "LunaMotionCore",
            path: "Sources/LunaMotionCore"
        ),
        .testTarget(
            name: "LunaMotionCoreTests",
            dependencies: ["LunaMotionCore"],
            path: "Tests/LunaMotionCoreTests"
        ),
    ]
)
