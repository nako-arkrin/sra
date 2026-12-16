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

    @MainActor
    func testUnavailableSelectionCanBeIdentifiedAndRemovedAfterRestart() throws {
        try withCatalog { root in
            let bundle = try makeApp("Original", at: root)
            let suite = "SRA-InstalledAppTests-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let original = try XCTUnwrap(InstalledApp.scan(directories: [root]).first)
            let model = AppModel(defaults: defaults)
            model.installed = [original]
            model.selected.insert(original.id)
            try files.removeItem(at: bundle)
            let reopened = AppModel(defaults: defaults)
            XCTAssertEqual(reopened.unavailableSelections.first?.id, original.id)
            XCTAssertEqual(reopened.unavailableSelections.first?.name, "\(original.name) · \(original.url.path)")
            reopened.selected.remove(original.id)
            XCTAssertTrue(reopened.unavailableSelections.isEmpty)
            XCTAssertTrue(AppModel(defaults: defaults).selected.isEmpty)
        }
    }

    @MainActor
    func testRequestedHostCatalogIncludesNewInstallWithoutPickerReload() async throws {
        let root = try makeCatalog()
        defer { try? files.removeItem(at: root) }
        let model = AppModel()
        let host = MacHostBackend(model: model, scan: { InstalledApp.scan(directories: [root]) })
        let before = await host.request("apps", body: Data())
        XCTAssertEqual(before, Data("[]".utf8))
        let bundle = try makeApp("New App", at: root)
        let expected = try XCTUnwrap(InstalledApp.scan(directories: [root]).first)
        XCTAssertEqual(expected.url, bundle)
        let response = await host.request("apps", body: Data())
        let data = try XCTUnwrap(response)
        let apps = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        XCTAssertEqual(apps.compactMap { ($0["app"] as? [String: String])?["value"] }, [expected.id])
        XCTAssertTrue(model.installed.isEmpty)
        XCTAssertEqual(host.catalogApp(id: expected.id)?.launchURL, bundle)
        try files.removeItem(at: bundle)
        XCTAssertNil(host.catalogApp(id: expected.id))
    }

    @MainActor
    func testVirtualDisplayLaunchReportsCreationAndAccessibilityFailures() async throws {
        let root = try makeCatalog()
        defer { try? files.removeItem(at: root) }
        _ = try makeApp("Editor", at: root)
        let scanned = InstalledApp.scan(directories: [root])
        let app = try XCTUnwrap(scanned.first)
        let suite = "SRA-InstalledAppTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(defaults: defaults)
        model.sharing = .all
        var attempts = 0
        var canCreateScreen = false
        let host = MacHostBackend(
            model: model, scan: { scanned }, screenRecordingAllowed: { true },
            virtualDisplayEnabled: true, peerIsTrusted: { $0 == "peer" },
            accessibilityAllowed: { false }, makeVirtualScreen: {
                attempts += 1
                guard canCreateScreen else { return nil }
                return .init(bounds: { CGRect(x: 1600, y: 0, width: 1920, height: 1080) })
            }
        )
        _ = await host.request("apps", body: Data())
        host.setHostPeers(["peer"])
        XCTAssertEqual(attempts, 1)

        let request = try JSONSerialization.data(withJSONObject: ["value": app.id, "peer": "peer"])
        let creationFailure = await host.launch(request)
        XCTAssertEqual(creationFailure, Data(#""virtual_display_unavailable""#.utf8))
        XCTAssertEqual(attempts, 2)

        canCreateScreen = true
        host.setHostPeers(["peer"])
        XCTAssertEqual(attempts, 3)
        let permissionFailure = await host.launch(request)
        XCTAssertEqual(permissionFailure, Data(#""virtual_display_accessibility_denied""#.utf8))
        XCTAssertEqual(attempts, 3)
    }

    private func withCatalog(_ test: (URL) throws -> Void) throws {
        let root = try makeCatalog()
        defer { try? files.removeItem(at: root) }
        try test(root)
    }

    private func makeCatalog() throws -> URL {
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        return root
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
