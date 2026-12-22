import AppKit
import XCTest
@testable import SRA

final class LaunchWindowsTests: XCTestCase {
    typealias Snapshot = MacHostBackend.LaunchWindows

    @MainActor
    func testHandoffMatchesOnlyANewWindowInTheOriginalProcess() {
        let owner = MacHostBackend.LaunchIdentity(pid: 4, bundle: "test", path: URL(fileURLWithPath: "/Test.app"),
                                                 launchedAt: Date(timeIntervalSince1970: 100))
        let before = Snapshot(processes: [4: owner], known: [10, 11], visible: [10: 4])
        func match(_ visible: [CGWindowID: pid_t]) -> Snapshot.Match? {
            Snapshot(processes: [4: owner], known: Set(visible.keys), visible: visible).newWindow(since: before)
        }
        XCTAssertNil(match([10: 4]))
        XCTAssertNil(match([11: 4])) // restoring a hidden window is not a new window
        XCTAssertNil(match([12: 4, 13: 4]))
        XCTAssertNil(match([12: 5]))
        XCTAssertEqual(match([10: 4, 12: 4]), .init(owner: owner, window: 12))
        let replacement = MacHostBackend.LaunchIdentity(pid: 4, bundle: owner.bundle, path: owner.path,
                                                       launchedAt: owner.launchedAt.addingTimeInterval(1))
        let restarted = Snapshot(processes: [4: replacement], known: [12], visible: [12: 4])
        XCTAssertNil(restarted.newWindow(since: before))
    }

    // Opt-in integration check on an authorized Mac with Chrome installed.
    @MainActor
    func testChromeLaunchHandoff() async throws {
        guard ProcessInfo.processInfo.environment["SRA_TEST_CHROME_HANDOFF"] == "1" else {
            throw XCTSkip("Requires a graphical session with Chrome installed")
        }
        _ = NSApplication.shared
        let app = try XCTUnwrap(InstalledApp.scan(directories: [URL(fileURLWithPath: "/Applications")])
            .first { $0.bundleID == "com.google.Chrome" })
        let profile = FileManager.default.temporaryDirectory.appendingPathComponent("SRA046-Probe-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: false)
        let args = ["--user-data-dir=" + profile.path, "--no-first-run", "--disable-sync", "--no-default-browser-check",
                    "--disable-background-networking", "--disable-component-update", "--disable-extensions"]
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.activates = false
        config.arguments = args + ["--new-window", "about:blank"]
        let previous = Set(NSRunningApplication.runningApplications(withBundleIdentifier: app.bundleID).map(\.processIdentifier))
        let browser = try await NSWorkspace.shared.openApplication(at: app.url, configuration: config)
        let pid = browser.processIdentifier
        guard !previous.contains(pid), browser.bundleIdentifier == app.bundleID else { return XCTFail("No isolated instance") }
        defer { if !browser.isTerminated { browser.terminate() } }
        for _ in 0..<60 {
            if Snapshot.snapshot(for: app)?.visible.values.contains(pid) == true { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let initial = try XCTUnwrap(Snapshot.snapshot(for: app)?.visible.first { $0.value == pid }?.key)
        let suite = "SRA.Test." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(defaults: defaults)
        model.selected = [app.id]
        // This test only launches an isolated app. No capture or input requests.
        let host = MacHostBackend(model: model, scan: { [app] }, screenRecordingAllowed: { true },
                                  virtualDisplayEnabled: true,
                                  peerIsTrusted: { $0 == "test" }, accessibilityAllowed: { true },
                                  makeVirtualScreen: { .init(bounds: { CGRect(x: 8000, y: 0, width: 1280, height: 800) }) })
        defer { host.stop() }
        _ = await host.request("apps", body: Data())
        host.setHostPeers(["test"])
        let request = try JSONSerialization.data(withJSONObject: ["value": app.id, "peer": "test"])
        let result = await host.launch(request) { url, config in
            config.arguments = args
            return try await NSWorkspace.shared.openApplication(at: url, configuration: config)
        }
        let response = try XCTUnwrap(result)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: response) as? [String:Any])
        XCTAssertEqual(payload["new_instance"] as? Bool, false)
        let created = try XCTUnwrap(payload["created_windows"] as? [NSNumber])
        XCTAssertEqual(created.count, 1)
        let id = try XCTUnwrap(created.first?.uint64Value)
        let native = CGWindowID(truncatingIfNeeded: id)
        XCTAssertNotEqual(native, initial)
        XCTAssertEqual(Snapshot.snapshot(for: app)?.visible[native], pid)
        XCTAssertEqual(Snapshot.snapshot(for: app)?.visible[initial], pid)
        let denied = await host.launch(request) { _, _ in browser }
        XCTAssertEqual(denied, Data(#""existing_window_access_required""#.utf8))
        browser.terminate()
        for _ in 0..<30 {
            if browser.isTerminated { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        if browser.isTerminated { try? FileManager.default.removeItem(at: profile) }
    }
}
