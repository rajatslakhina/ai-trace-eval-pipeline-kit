// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "AITrace",
    // Only platforms CI actually builds: macOS (swift build/test) and iOS (xcodebuild, iOS Simulator).
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "AITrace", targets: ["AITrace"])
    ],
    targets: [
        .target(name: "AITrace"),
        .testTarget(name: "AITraceTests", dependencies: ["AITrace"])
    ]
)
