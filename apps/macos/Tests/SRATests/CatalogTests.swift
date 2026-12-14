import XCTest
@testable import SRA

final class CatalogTests: XCTestCase {
    func testLibraryMergesCatalogsWithoutCollapsingTheSameAppAcrossDevices() {
        let desk = RemoteDevice(id: "desk", name: "Desk Mac")
        let studio = RemoteDevice(id: "studio", name: "Studio Mac")
        let deskEditor = RemoteApp(id: "editor", name: "Editor", icon: nil, device: desk)
        let studioEditor = RemoteApp(id: "editor", name: "Editor", icon: nil, device: studio)
        let studioPainter = RemoteApp(id: "paint", name: "Painter", icon: nil, device: studio)
        var library = RemoteAppLibrary()
        library.replace([studioPainter, studioEditor], for: studio.id)
        library.replace([deskEditor], for: desk.id)

        let editors = library.apps(for: nil, matching: "EDITOR")
        XCTAssertEqual(editors.map(\.device.name), ["Desk Mac", "Studio Mac"])
        XCTAssertEqual(Set(editors.map(\.libraryID)).count, 2)
        XCTAssertEqual(library.apps(for: studio.id), [studioEditor, studioPainter])
        XCTAssertEqual(library.apps(for: desk.id), [deskEditor])
    }

    func testLibraryRetainsUnavailableAppsButRemovesUnpairedOrUnsharedApps() {
        let device = RemoteDevice(id: "host", name: "Host Mac")
        let editor = RemoteApp(id: "editor", name: "Editor", icon: nil, device: device)
        var library = RemoteAppLibrary()
        library.replace([editor], for: device.id)
        XCTAssertTrue(library.availablePeers.contains(device.id))

        library.markUnavailable(device.id)
        XCTAssertFalse(library.availablePeers.contains(device.id))
        XCTAssertEqual(library.apps(for: nil), [editor])
        XCTAssertEqual(library.devices, [device])

        library.replace([], for: device.id)
        XCTAssertTrue(library.availablePeers.contains(device.id))
        XCTAssertTrue(library.apps(for: nil).isEmpty)

        library.replace([editor], for: device.id)
        library.retainPaired([])
        XCTAssertTrue(library.apps(for: nil).isEmpty)
        XCTAssertTrue(library.devices.isEmpty)
        XCTAssertTrue(library.availablePeers.isEmpty)
    }

    func testCatalogPreservesExactIDsAndOptionalIcons() throws {
        let device = RemoteDevice(id: "host", name: "Host")
        let catalog = try XCTUnwrap(RemoteApp.catalog(from: [
            "response": true,
            "apps": [
                ["app": ["value": "stable"], "name": "Editor", "icon_png": [137, 80]],
                ["app": ["value": "beta"], "name": "Editor"],
                ["app": ["value": "beta"], "name": "Duplicate"],
            ],
        ], device: device))
        XCTAssertEqual(catalog.map(\.id), ["stable", "beta"])
        XCTAssertEqual(catalog.first?.icon, Data([137, 80]))
        XCTAssertNil(catalog.last?.icon)
        XCTAssertNil(RemoteApp.catalog(from: ["response": false, "apps": []], device: device))
    }

    func testHostPolicyEncodesAppScopeAndIndependentWindowOptIn() {
        let policy = HostPolicy(mode: .selected, selected: ["exact-id"], openWindowPeers: ["approved"])
        XCTAssertEqual(policy.wireValue(for: "approved")["apps"] as? [String: [String]], ["selected": ["exact-id"]])
        XCTAssertEqual(policy.wireValue(for: "approved")["allow_existing_windows"] as? Bool, true)
        XCTAssertEqual(policy.wireValue(for: "other")["allow_existing_windows"] as? Bool, false)
        XCTAssertEqual(HostPolicy(mode: .all).wireValue(for: "other")["apps"] as? String, "open")
    }

    @MainActor
    func testTighteningPolicyDoesNotWaitForCatalogReload() {
        let suite = "SRA-CatalogTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(defaults: defaults)
        model.sharing = .all
        XCTAssertTrue(model.policy.shares("not-selected"))
        model.reloadApps()
        model.sharing = .selected
        XCTAssertTrue(model.installed.isEmpty)
        XCTAssertFalse(model.policy.shares("not-selected"))
        XCTAssertEqual(defaults.string(forKey: "sharingMode"), SharingMode.selected.rawValue)
    }
}
