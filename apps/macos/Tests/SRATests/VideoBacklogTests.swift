import XCTest
@testable import SRA

final class VideoBacklogTests: XCTestCase {
    func testOverflowInvalidatesDependentsAndWaitsForNewKeyframe() {
        let queue = VideoBacklog(limit: 2)
        var requests = 0
        func reserve(_ key: Bool = false) -> VideoBacklog.Ticket? {
            queue.reserve(window: 1, keyframe: key) { requests += 1 }
        }
        var tickets = [reserve(true)!, reserve()!]
        let other = queue.reserve(window: 2, keyframe: true) { XCTFail() }!
        XCTAssertTrue(tickets[0].hasNewer)
        XCTAssertNil(reserve())
        XCTAssertFalse(tickets[0].valid)
        XCTAssertFalse(tickets[1].valid)
        XCTAssertTrue(other.valid)
        XCTAssertEqual(requests, 0)
        tickets.removeAll()
        XCTAssertEqual(requests, 1)
        XCTAssertNil(reserve())
        XCTAssertEqual(requests, 1)
        let key = reserve(true)!
        XCTAssertTrue(key.valid)
        XCTAssertFalse(key.hasNewer)
        XCTAssertNotNil(reserve())
    }

    func testRecoveryFrameReplacesFullQueueWithoutRequestingAnother() throws {
        let queue = VideoBacklog(limit: 1)
        let old = try XCTUnwrap(queue.reserve(window: 1, keyframe: false) { XCTFail() })
        let recovery = try XCTUnwrap(queue.reserve(window: 1, keyframe: true) { XCTFail() })
        XCTAssertFalse(old.valid)
        XCTAssertTrue(recovery.valid)
        withExtendedLifetime(old) {}
    }

    func testClosingWindowCancelsOldRefreshWithoutAffectingReusedID() {
        let queue = VideoBacklog(limit: 1)
        var old = queue.reserve(window: 7, keyframe: true) { XCTFail() }
        XCTAssertNil(queue.reserve(window: 7, keyframe: false) { XCTFail() })
        queue.reset(7)
        let next = queue.reserve(window: 7, keyframe: true) { XCTFail() }
        XCTAssertFalse(old!.valid)
        old = nil
        XCTAssertTrue(next!.valid)
    }
}
