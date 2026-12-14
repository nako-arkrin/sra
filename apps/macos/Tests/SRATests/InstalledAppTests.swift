import XCTest
@testable import SRA

final class InstalledAppTests: XCTestCase {
    private let files = FileManager.default

    func testSameBundleIDDifferentPathsStaySeparate() throws {
        try withCatalog { root in
            let stable = try makeApp("Example", at: root, version: "1.0")
            let beta = try makeApp("Example Beta", at: root, version: "2.0")
            let apps = InstalledApp.scan(directories: [root])
            XCTAssertEqual(apps.count, 2)
            XCTAssertEqual(Set(apps.map(\.bundleID)), ["test.example.app"])
            XCTAssertEqual(Set(apps.compactMap(\.version)), ["1.0", "2.0"])
            XCTAssertEqual(Set(apps.map(\.id)).count, 2)
            let selected = try XCTUnwrap(apps.first { $0.url == stable })
            XCTAssertEqual(selected.launchURL, stable)

            try files.removeItem(at: stable)
            XCTAssertNil(selected.launchURL)
            let remaining = InstalledApp.scan(directories: [root])
            XCTAssertEqual(remaining.map(\.launchURL), [beta])
            XCTAssertTrue(InstalledApp.availableSelection([selected.id, "test.example.app"], in: remaining).isEmpty)

            try files.createSymbolicLink(at: stable, withDestinationURL: beta)
            XCTAssertNil(selected.launchURL)
            XCTAssertEqual(InstalledApp.scan(directories: [root]).count, 1)
        }
    }

    func testAgentIsExcludedAndSeparateSystemDirectoryIsScanned() throws {
        try withCatalog { root in
            let system = root.appendingPathComponent("Cryptex Applications")
            let safari = try makeApp("System Browser", at: system)
            _ = try makeApp("Menu Agent", at: root, agent: true)
            let apps = InstalledApp.scan(directories: [root, system])
            XCTAssertEqual(apps.map(\.url), [safari])
        }
    }

    func testUnavailableSelectionReturnsOnlyAtItsOriginalPath() throws {
        try withCatalog { root in
            let original = try makeApp("Original", at: root)
            let initial = try XCTUnwrap(InstalledApp.scan(directories: [root]).first)
            let selected: Set<String> = [initial.id]
            try files.removeItem(at: original)
            _ = try makeApp("Another Copy", at: root)
            let offline = InstalledApp.scan(directories: [root])
            XCTAssertEqual(InstalledApp.availableSelection(selected, in: offline), [])
            XCTAssertEqual(InstalledApp.unavailableSelection(selected, in: offline), selected)
            _ = try makeApp("Original", at: root)
            let online = InstalledApp.scan(directories: [root])
            XCTAssertEqual(InstalledApp.availableSelection(selected, in: online), selected)
            XCTAssertEqual(InstalledApp.unavailableSelection(selected, in: online), [])
        }
    }

    private func withCatalog(_ test: (URL) throws -> Void) throws {
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        try test(root)
    }

    private func makeApp(_ name: String, at root: URL, version: String = "1.0", agent: Bool = false) throws -> URL {
        let bundle = root.appendingPathComponent("\(name).app", isDirectory: true)
        let contents = bundle.appendingPathComponent("Contents")
        let binaryDirectory = contents.appendingPathComponent("MacOS")
        try files.createDirectory(at: binaryDirectory, withIntermediateDirectories: true)
        let info: [String: Any] = [
            "CFBundleIdentifier": "test.example.app", "CFBundleExecutable": "App",
            "CFBundleShortVersionString": version, "LSUIElement": agent
        ]
        let plist = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try plist.write(to: contents.appendingPathComponent("Info.plist"))
        let binary = binaryDirectory.appendingPathComponent("App")
        try Data().write(to: binary)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        return bundle
    }
}
