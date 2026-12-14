import XCTest
@testable import SRA

final class RemoteAudioTests: XCTestCase {
    func testCaptureQueueKeepsNewestCompleteBlocksAndPartialTail() {
        let queue = RemotePCMQueue(capacity: 2)
        let a = Data(repeating: 1, count: RemotePCM.byteCount)
        let b = Data(repeating: 2, count: RemotePCM.byteCount)
        let c = Data(repeating: 3, count: RemotePCM.byteCount)
        queue.append(a + b + c + a.prefix(2))
        XCTAssertEqual(queue.take(), [b, c])
        XCTAssertTrue(queue.take().isEmpty)
        queue.append(Data(a.dropFirst(2)))
        XCTAssertEqual(queue.take(), [a])
    }

    func testLargeCaptureBufferKeepsLeadingSamplesAndJoinsPartialTail() {
        let queue = RemotePCMQueue()
        let first = Array(repeating: Float(1), count: RemotePCM.frames)
        let second = Array(repeating: Float(0), count: RemotePCM.frames)
        let third = Array(repeating: Float(-1), count: RemotePCM.frames)
        let split = 64
        (first + second + third.prefix(split)).withUnsafeBufferPointer { queue.append(samples: $0) }
        XCTAssertEqual(queue.take(), [
            Data((0 ..< RemotePCM.frames).flatMap { _ in [UInt8(0xff), 0x7f] }),
            Data(repeating: 0, count: RemotePCM.byteCount),
        ])
        XCTAssertTrue(queue.take().isEmpty)
        Array(third.dropFirst(split)).withUnsafeBufferPointer { queue.append(samples: $0) }
        XCTAssertEqual(queue.take(), [Data((0 ..< RemotePCM.frames).flatMap { _ in [UInt8(0x01), 0x80] })])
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
