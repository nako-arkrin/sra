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
        let first = Array(repeating: Float(1), count: RemotePCM.samplesPerBlock)
        let second = Array(repeating: Float(0), count: RemotePCM.samplesPerBlock)
        let third = Array(repeating: Float(-1), count: RemotePCM.samplesPerBlock)
        let split = 64
        (first + second + third.prefix(split)).withUnsafeBufferPointer { queue.append(samples: $0) }
        XCTAssertEqual(queue.take(), [
            Data((0 ..< RemotePCM.samplesPerBlock).flatMap { _ in [UInt8(0xff), 0x7f] }),
            Data(repeating: 0, count: RemotePCM.byteCount),
        ])
        XCTAssertTrue(queue.take().isEmpty)
        Array(third.dropFirst(split)).withUnsafeBufferPointer { queue.append(samples: $0) }
        XCTAssertEqual(queue.take(), [Data((0 ..< RemotePCM.samplesPerBlock).flatMap { _ in [UInt8(0x01), 0x80] })])
    }

    func testPlanarStereoInterleavesLeftAndRightChannels() {
        let queue = RemotePCMQueue()
        let left = Array(repeating: Float(1), count: RemotePCM.frames)
        let right = Array(repeating: Float(-1), count: RemotePCM.frames)
        left.withUnsafeBufferPointer { l in
            right.withUnsafeBufferPointer { r in
                queue.append(left: l, right: r)
            }
        }
        let expected = Data((0 ..< RemotePCM.frames).flatMap { _ in [UInt8(0xff), 0x7f, 0x01, 0x80] })
        XCTAssertEqual(queue.take(), [expected])
    }

    func testPlaybackInboxCoalescesAndRetainsStopBeforeNewAudio() {
        let inbox = RemoteAudioInbox()
        let a = Data(repeating: 1, count: RemotePCM.byteCount)
        let b = Data(repeating: 2, count: RemotePCM.byteCount)
        let c = Data(repeating: 3, count: RemotePCM.byteCount)
        let d = Data(repeating: 4, count: RemotePCM.byteCount)
        XCTAssertTrue(inbox.append(instance: 1, packet: .pcm(a)))
        XCTAssertFalse(inbox.append(instance: 1, packet: .stop))
        XCTAssertFalse(inbox.append(instance: 1, packet: .pcm(a)))
        XCTAssertFalse(inbox.append(instance: 1, packet: .pcm(b)))
        XCTAssertFalse(inbox.append(instance: 1, packet: .pcm(c)))
        XCTAssertFalse(inbox.append(instance: 1, packet: .pcm(d)))
        let packets = inbox.drain()[1] ?? []
        XCTAssertEqual(packets.count, 4)
        guard case .stop = packets.first, case .pcm(let second) = packets[1], case .pcm(let last) = packets.last else {
            return XCTFail("Expected stop followed by newest 3 stereo packets")
        }
        XCTAssertEqual(second, b)
        XCTAssertEqual(last, d)
        XCTAssertTrue(inbox.append(instance: 1, packet: .pcm(a)))
        inbox.clear()
        XCTAssertTrue(inbox.drain().isEmpty)
    }
}
