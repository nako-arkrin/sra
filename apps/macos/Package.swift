// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "SRA",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "SRA"),
        .testTarget(name: "SRATests", dependencies: ["SRA"])
    ]
)
