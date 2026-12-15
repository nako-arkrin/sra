// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "SRA",
    platforms: [.macOS(.v14)],
    targets: [
        .systemLibrary(name: "CSRA"),
        .target(name: "VirtualDisplayBridge"),
        .executableTarget(name: "SRA", dependencies: ["CSRA", "VirtualDisplayBridge"]),
        .testTarget(name: "SRATests", dependencies: ["SRA"])
    ]
)
