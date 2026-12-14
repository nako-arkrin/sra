import AppKit
import UniformTypeIdentifiers
import XCTest
@testable import SRA

final class FileDropAndAssociationTests: XCTestCase {
    func testDocumentTypesExtractsAndNormalizesExtensionsAndUTIs() {
        let info: [String: Any] = [
            "CFBundleDocumentTypes": [
                [
                    "CFBundleTypeExtensions": [".TXT", " md ", ""],
                    "LSItemContentTypes": ["Public.Plain-Text", ""],
                ],
                [
                    "CFBundleTypeExtensions": ["txt", "PDF"],
                    "LSItemContentTypes": ["com.adobe.pdf"],
                ],
            ]
        ]

        let types = InstalledApp.documentTypes(from: info)
        XCTAssertEqual(types.extensions, ["md", "pdf", "txt"])
        XCTAssertEqual(types.contentTypes, ["com.adobe.pdf", "public.plain-text"])
    }

    func testRemoteAppCatalogDecodesFileAssociationsAndPartitionsMatchingApps() {
        let device = RemoteDevice(id: "host-1", name: "Mac Studio")
        let payload: [String: Any] = [
            "response": true,
            "apps": [
                [
                    "app": ["value": "preview"],
                    "name": "Preview",
                    "file_extensions": ["pdf"],
                    "content_types": ["public.image"],
                ],
                [
                    "app": ["value": "textedit"],
                    "name": "TextEdit",
                    "file_extensions": ["txt", "md"],
                    "content_types": ["public.plain-text"],
                ],
                [
                    "app": ["value": "calculator"],
                    "name": "Calculator",
                ],
            ],
        ]

        let catalog = RemoteApp.catalog(from: payload, device: device) ?? []
        XCTAssertEqual(catalog.count, 3)
        XCTAssertEqual(catalog[0].fileExtensions, ["pdf"])
        XCTAssertEqual(catalog[0].contentTypes, ["public.image"])

        // PNG conforms to public.image
        let pngURL = URL(fileURLWithPath: "/tmp/photo.png")
        let pngPartition = RemoteApp.partitionApps(for: pngURL, from: catalog)
        XCTAssertEqual(pngPartition.recommended.map(\.id), ["preview"])
        XCTAssertEqual(pngPartition.other.map(\.id), ["textedit", "calculator"])

        // Markdown matches TextEdit by extension
        let mdURL = URL(fileURLWithPath: "/tmp/readme.md")
        let mdPartition = RemoteApp.partitionApps(for: mdURL, from: catalog)
        XCTAssertEqual(mdPartition.recommended.map(\.id), ["textedit"])
        XCTAssertEqual(mdPartition.other.map(\.id), ["preview", "calculator"])
    }

    func testHostPolicyFilesPermissionDefaultsOffAndEncodesPerPeer() {
        var policy = HostPolicy()
        XCTAssertFalse(policy.allowsFiles(for: "peer-a"))
        XCTAssertEqual(policy.wireValue(for: "peer-a")["files"] as? Bool, false)

        policy.fileSharingPeers.insert("peer-a")
        XCTAssertTrue(policy.allowsFiles(for: "peer-a"))
        XCTAssertFalse(policy.allowsFiles(for: "peer-b"))
        XCTAssertEqual(policy.wireValue(for: "peer-a")["files"] as? Bool, true)
        XCTAssertEqual(policy.wireValue(for: "peer-b")["files"] as? Bool, false)
    }

    func testRemoteFileDropNormalizesCoordinatesAndFiltersDirectories() throws {
        let rect = CGRect(x: 100, y: 50, width: 200, height: 100)
        // Top-left in AppKit coordinates is (minX, maxY) -> normalized (0, 0)
        let topLeft = RemoteFileDrop.normalizedPoint(CGPoint(x: 100, y: 150), in: rect)
        XCTAssertEqual(topLeft.x, 0.0, accuracy: 0.001)
        XCTAssertEqual(topLeft.y, 0.0, accuracy: 0.001)

        // Bottom-right in AppKit coordinates is (maxX, minY) -> normalized (1, 1)
        let bottomRight = RemoteFileDrop.normalizedPoint(CGPoint(x: 300, y: 50), in: rect)
        XCTAssertEqual(bottomRight.x, 1.0, accuracy: 0.001)
        XCTAssertEqual(bottomRight.y, 1.0, accuracy: 0.001)

        // Out-of-bounds points clamp to [0, 1]
        let clamped = RemoteFileDrop.normalizedPoint(CGPoint(x: -50, y: 999), in: rect)
        XCTAssertEqual(clamped.x, 0.0, accuracy: 0.001)
        XCTAssertEqual(clamped.y, 0.0, accuracy: 0.001)

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sra-drop-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("doc.txt")
        try Data("hello".utf8).write(to: file)

        let paths = RemoteFileDrop.regularFilePaths(from: [dir, file])
        XCTAssertEqual(paths, [file.standardizedFileURL.path])
    }

    #if DEBUG || SRA_EXPERIMENTAL_TRIAL
    @MainActor
    func testProxyChannelRoundTripsDropFilesMessage() async throws {
        let (a, b) = try ProxyChannel.pair()
        let sender = ProxyChannel(input: a, output: a)
        let receiver = ProxyChannel(input: b, output: b)
        let drop = RemoteFileDrop(window: WireID(value: 42), paths: ["/tmp/sample.txt"], x: 0.3, y: 0.7)

        let received = expectation(description: "dropFiles message received")
        var got: ProxyMessage?
        receiver.start { message, _ in
            got = message
            received.fulfill()
        } ended: {}

        sender.send(.init(kind: .dropFiles, id: 42, fileDrop: drop))
        await fulfillment(of: [received], timeout: 2)

        XCTAssertEqual(got?.kind, .dropFiles)
        XCTAssertEqual(got?.id, 42)
        XCTAssertEqual(got?.fileDrop, drop)
        sender.disconnect()
        receiver.disconnect()
    }
    #endif

    @MainActor
    func testHostBackendRejectsFileOpenWhenPolicyDisallowsOrPathOutsideStaging() async throws {
        let suite = "sra.filetest.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sra-app-test-\(UUID().uuidString)")
        let bundle = dir.appendingPathComponent("Editor.app")
        let macos = bundle.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: macos, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let exec = macos.appendingPathComponent("Editor")
        try Data("#!/bin/sh\n".utf8).write(to: exec)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exec.path)
        let plist: [String: Any] = [
            "CFBundleIdentifier": "io.example.editor",
            "CFBundleExecutable": "Editor",
            "CFBundleName": "Editor",
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try plistData.write(to: bundle.appendingPathComponent("Contents/Info.plist"))

        let scanned = InstalledApp.scan(directories: [dir])
        let app = try XCTUnwrap(scanned.first)

        let model = AppModel(defaults: defaults, profile: "test-\(UUID().uuidString)", name: "Host")
        model.sharing = .all

        let backend = MacHostBackend(
            model: model,
            scan: { scanned },
            screenRecordingAllowed: { true },
            peerIsTrusted: { $0 == "peer-1" }
        )
        _ = await backend.request("apps", body: Data())

        let outsideFile = dir.appendingPathComponent("outside.txt")
        try Data("secret".utf8).write(to: outsideFile)

        // 1. Policy has fileSharingPeers empty -> rejected
        let payload1 = try JSONSerialization.data(withJSONObject: [
            "transfer_id": 1,
            "name": "outside.txt",
            "path": outsideFile.path,
            "app": app.id,
            "action": "open_with_app",
            "peer": "peer-1",
        ])
        let res1 = await backend.openFile(payload1)
        XCTAssertNil(res1)

        // 2. Enable fileSharingPeers, but file is outside sra-file-transfers staging dir -> rejected
        model.fileSharingPeers.insert("peer-1")
        let res2 = await backend.openFile(payload1)
        XCTAssertNil(res2)

        // 3. Screen recording denied -> returns "screen_recording_denied"
        let deniedBackend = MacHostBackend(
            model: model,
            scan: { scanned },
            screenRecordingAllowed: { false },
            peerIsTrusted: { $0 == "peer-1" }
        )
        _ = await deniedBackend.request("apps", body: Data())
        let res3 = await deniedBackend.openFile(payload1)
        XCTAssertEqual(res3, Data(#""screen_recording_denied""#.utf8))
    }
}
