// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MFlowCore",
    platforms: [.macOS(.v14)],
    products: [.library(name: "MFlowCore", targets: ["MFlowCore"])],
    targets: [
        .target(name: "MFlowCore"),
        .testTarget(name: "MFlowCoreTests", dependencies: ["MFlowCore"]),
    ]
)
