// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CellUse",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "CellUse", targets: ["CellUse"]),
        .library(name: "CellUseTunnel", targets: ["CellUseTunnel"]),
        .library(name: "SkydiveDeepSeek", targets: ["SkydiveDeepSeek"])
    ],
    targets: [
        .target(name: "CellUse"),
        .target(name: "CellUseTunnel"),
        .target(name: "SkydiveDeepSeek", dependencies: ["CellUse"]),
        .testTarget(name: "CellUseTests", dependencies: ["CellUse"]),
        .testTarget(name: "CellUseTunnelTests", dependencies: ["CellUseTunnel"]),
        .testTarget(name: "SkydiveDeepSeekTests", dependencies: ["SkydiveDeepSeek", "CellUse"])
    ]
)
