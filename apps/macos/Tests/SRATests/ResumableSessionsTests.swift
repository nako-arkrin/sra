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
}
