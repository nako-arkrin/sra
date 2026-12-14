// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "SRA",
    platforms: [.macOS(.v14)],
    targets: [
        .systemLibrary(name: "CSRA"),
        .executableTarget(name: "SRA", dependencies: ["CSRA"]),
        .testTarget(name: "SRATests", dependencies: ["SRA"])
    ]
)
