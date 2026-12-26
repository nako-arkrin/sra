import AppKit
import XCTest
@testable import SRA

final class ScreenSharingDesktopTests: XCTestCase {
    func testHostPolicyScopesRemoteDesktopStrictlyToAuthorizedPeers() {
        var selectedPolicy = HostPolicy(
            mode: .selected,
            selected: ["app-1"],
            allInstalledAppIDs: ["app-1", "app-2"],
            remoteDesktopPeers: ["trusted-desktop-peer"]
        )
        XCTAssertTrue(selectedPolicy.allowsRemoteDesktop(for: "trusted-desktop-peer"))
        XCTAssertFalse(selectedPolicy.allowsRemoteDesktop(for: "other-peer"))

        XCTAssertEqual(
            selectedPolicy.wireValue(for: "trusted-desktop-peer")["apps"] as? [String: [String]],
            ["selected": ["app-1", RemoteApp.remoteDesktopID].sorted()]
        )
        XCTAssertEqual(
            selectedPolicy.wireValue(for: "other-peer")["apps"] as? [String: [String]],
            ["selected": ["app-1"]]
        )

        selectedPolicy.mode = .all
        XCTAssertEqual(selectedPolicy.wireValue(for: "trusted-desktop-peer")["apps"] as? String, "open")
        // Other peers in .all mode still get all installed apps without remoteDesktopID
        XCTAssertEqual(
            selectedPolicy.wireValue(for: "other-peer")["apps"] as? [String: [String]],
            ["selected": ["app-1", "app-2"]]
        )
    }

    func testRemoteDesktopIsPinnedFirstInLibraryAndExcludedFromFileHandlers() {
        let host = RemoteDevice(id: "host-a", name: "Studio Mac")
        let calculator = RemoteApp(id: "calc", name: "Activity Monitor", icon: nil, device: host,
                                   fileExtensions: ["txt"])
        let screenSharing = RemoteApp(id: RemoteApp.remoteDesktopID, name: "Screen Sharing", icon: nil,
                                      device: host, fileExtensions: ["*"])
        var library = RemoteAppLibrary()
        library.replace([calculator, screenSharing], for: host.id)

        let ordered = library.apps(for: host.id)
        XCTAssertEqual(ordered.map(\.id), [RemoteApp.remoteDesktopID, "calc"])

        let partitioned = RemoteApp.partitionApps(
            for: URL(fileURLWithPath: "/tmp/notes.txt"),
            from: ordered
        )
        XCTAssertEqual(partitioned.recommended.map(\.id), ["calc"])
        XCTAssertTrue(partitioned.other.isEmpty)
    }

    @MainActor
    func testHostBackendLaunchesOnDemandVirtualDesktopOnlyForAuthorizedPeerAndCleansUpOnQuit() async throws {
        let suite = "SRA-ScreenSharingDesktopTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let model = AppModel(defaults: defaults, profile: suite, name: "Test Host")
        var virtualCreatedCount = 0
        var activeVirtualBounds: CGRect? = CGRect(x: 1920, y: 0, width: 1920, height: 1200)

        let backend = MacHostBackend(
            model: model,
            scan: { [] },
            screenRecordingAllowed: { true },
            virtualDisplayEnabled: false,
            peerIsTrusted: { $0 == "peer-ok" || $0 == "peer-no-desktop" },
            accessibilityAllowed: { true },
            makeVirtualScreen: {
                virtualCreatedCount += 1
                return HostVirtualDisplay.Screen(bounds: { activeVirtualBounds })
            }
        )
        backend.setHostPeers(["peer-ok", "peer-no-desktop"])
        model.remoteDesktopPeers = ["peer-ok"]

        // Unauthorized peer cannot launch Screen Sharing
        let deniedLaunch = try JSONSerialization.data(withJSONObject: [
            "value": RemoteApp.remoteDesktopID,
            "peer": "peer-no-desktop",
        ])
        let deniedReply = await backend.launch(deniedLaunch)
        XCTAssertNil(deniedReply)
        XCTAssertEqual(virtualCreatedCount, 0)

        // Authorized peer launches Screen Sharing and brings up on-demand virtual display
        let allowedLaunch = try JSONSerialization.data(withJSONObject: [
            "value": RemoteApp.remoteDesktopID,
            "peer": "peer-ok",
        ])
        let rawLaunchData = await backend.launch(allowedLaunch)
        let launchData = try XCTUnwrap(rawLaunchData)
        let launchJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: launchData) as? [String: Any])
        let instance = try XCTUnwrap((launchJSON["instance"] as? NSNumber)?.uint64Value)
        let createdWindows = try XCTUnwrap(launchJSON["created_windows"] as? [NSNumber])
        XCTAssertEqual(createdWindows.count, 1)
        XCTAssertEqual(virtualCreatedCount, 1)
        XCTAssertTrue(backend.isInstanceRunning(instance))

        // Quitting Screen Sharing stops the desktop session cleanly
        let quitBody = try JSONSerialization.data(withJSONObject: [
            "instance": instance,
            "app": RemoteApp.remoteDesktopID,
            "peer": "peer-ok",
        ])
        XCTAssertTrue(backend.quitOwned(quitBody))
        XCTAssertFalse(backend.isInstanceRunning(instance))
        activeVirtualBounds = nil
        backend.stop()
    }

    #if DEBUG || SRA_EXPERIMENTAL_TRIAL
    @MainActor
    func testScreenSharingWindowUsesUnifiedToolbarAndTracksDisplayContext() throws {
        let surface = RemoteSurface(
            window: WireID(value: 42),
            app: WireID(value: RemoteApp.remoteDesktopID),
            title: "Screen Sharing Virtual Display",
            bounds: .init(x: 0, y: 0, width: 1440, height: 900),
            instance: WireID(value: 1),
            parent: nil,
            canQuit: true
        )
        XCTAssertTrue(surface.isRemoteDesktop)

        let remoteWindow = RemoteWindow(
            surface: surface,
            hostName: "羽炘的 Mac mini",
            deliver: { _ in },
            localIME: true,
            requestResize: { _, _ in }
        )
        defer { remoteWindow.close() }

        let nsWindow = try XCTUnwrap(remoteWindow.window)
        XCTAssertEqual(nsWindow.title, "羽炘的 Mac mini")
        XCTAssertNotNil(nsWindow.toolbar)
        XCTAssertEqual(nsWindow.toolbar?.displayMode, .iconOnly)
        XCTAssertFalse(nsWindow.standardWindowButton(.closeButton)?.isHidden ?? true)

        var actions: [ScreenSharingToolbarController.Action] = []
        let controller = ScreenSharingToolbarController { actions.append($0) }
        XCTAssertTrue(controller.isControlling)
        XCTAssertTrue(controller.isVirtualDisplay)
        XCTAssertTrue(controller.isDynamicResolution)

        controller.applyContextMenus([
            .init(id: "sra.desktop.menu.displays", title: "Displays", enabled: true, checked: false,
                  shortcut: "", modifiers: 0, children: [
                      .init(id: "sra.desktop.display:virtual", title: "Virtual", enabled: true, checked: false,
                            shortcut: "", modifiers: 0, children: []),
                      .init(id: "sra.desktop.display:1", title: "Display 1", enabled: true, checked: true,
                            shortcut: "", modifiers: 0, children: []),
                  ]),
            .init(id: "sra.desktop.menu.view", title: "View", enabled: true, checked: false,
                  shortcut: "", modifiers: 0, children: [
                      .init(id: "sra.desktop.dynamic_resolution", title: "Dynamic Resolution", enabled: false,
                            checked: false, shortcut: "", modifiers: 0, children: []),
                  ]),
        ])
        XCTAssertFalse(controller.isVirtualDisplay)
        XCTAssertFalse(controller.isDynamicResolution)
        XCTAssertEqual(controller.displays.count, 2)
        _ = actions
    }
    #endif
}
