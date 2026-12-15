import XCTest
@testable import SRA

final class ResumableSessionsTests: XCTestCase {
    private let session = String(repeating: "ab", count: 32)

    func testRecordsOnlyWellFormedSessionsPerHost() {
        var sessions = ResumableSessions()
        sessions.record(session, for: "host")
        sessions.record("short", for: "other")
        sessions.record(nil, for: "host")
        XCTAssertEqual(sessions.session(for: "host"), session)
        XCTAssertNil(sessions.session(for: "other"))
    }

    func testNewSessionReplacesTheSavedOneAndForgetRemovesIt() {
        var sessions = ResumableSessions(["host": session])
        let next = String(repeating: "cd", count: 32)
        sessions.record(next, for: "host")
        XCTAssertEqual(sessions.session(for: "host"), next)
        sessions.forget("host")
        XCTAssertNil(sessions.session(for: "host"))
    }

    func testDropsMalformedStoredSessions() {
        let sessions = ResumableSessions(["host": session, "bad": String(repeating: "z", count: 64)])
        XCTAssertEqual(sessions.sessions, ["host": session])
    }

    func testReconnectSnapshotRetainsMatchingWindowAndLeavesAbsentWindowsForRemoval() {
        func surface(_ id: UInt64, instance: UInt64, title: String = "Editor") -> RemoteSurface {
            RemoteSurface(window: .init(value: id), app: .init(value: "editor"), title: title,
                          instance: .init(value: instance))
        }
        var snapshot = ReconnectWindowSnapshot(missing: [1, 2, 3])
        XCTAssertTrue(snapshot.retain(surface(1, instance: 10, title: "Updated"),
                                      matching: surface(1, instance: 10)))
        XCTAssertFalse(snapshot.retain(surface(2, instance: 21), matching: surface(2, instance: 20)))
        XCTAssertFalse(snapshot.retain(surface(4, instance: 40), matching: nil))
        XCTAssertEqual(snapshot.missing, [2, 3])
        snapshot.remove(2)
        XCTAssertEqual(snapshot.missing, [3])
    }
}
