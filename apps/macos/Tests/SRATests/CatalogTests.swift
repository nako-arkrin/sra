import XCTest
@testable import SRA

final class CatalogTests: XCTestCase {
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
