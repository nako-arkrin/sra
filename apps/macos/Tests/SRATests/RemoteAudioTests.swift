import XCTest
@testable import SRA

final class RemoteAudioTests: XCTestCase {
    func testCaptureQueueKeepsNewestCompleteBlocksAndPartialTail() {
        let queue = RemotePCMQueue()
        let a = Data(repeating: 1, count: RemotePCM.byteCount)
        let b = Data(repeating: 2, count: RemotePCM.byteCount)
        let c = Data(repeating: 3, count: RemotePCM.byteCount)
        queue.append(a + b + c + a.prefix(2))
        XCTAssertEqual(queue.take(), [b, c])
        XCTAssertTrue(queue.take().isEmpty)
        queue.append(Data(a.dropFirst(2)))
        XCTAssertEqual(queue.take(), [a])
    }

    func testPlaybackInboxCoalescesAndRetainsStopBeforeNewAudio() {
        let inbox = RemoteAudioInbox()
        let a = Data(repeating: 1, count: RemotePCM.byteCount)
        let b = Data(repeating: 2, count: RemotePCM.byteCount)
        XCTAssertTrue(inbox.append(instance: 1, packet: .pcm(a)))
        XCTAssertFalse(inbox.append(instance: 1, packet: .stop))
        XCTAssertFalse(inbox.append(instance: 1, packet: .pcm(a)))
        XCTAssertFalse(inbox.append(instance: 1, packet: .pcm(b)))
        let packets = inbox.drain()[1] ?? []
        XCTAssertEqual(packets.count, 2)
        guard case .stop = packets.first, case .pcm(let pcm) = packets.last else {
            return XCTFail("Expected stop before newest audio")
        }
        XCTAssertEqual(pcm, b)
        XCTAssertTrue(inbox.append(instance: 1, packet: .pcm(a)))
        inbox.clear()
        XCTAssertTrue(inbox.drain().isEmpty)
    }
}
