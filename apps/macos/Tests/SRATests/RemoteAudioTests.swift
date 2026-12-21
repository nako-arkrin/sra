import XCTest
@testable import SRA

final class RemoteAudioTests: XCTestCase {
    func testCaptureWakeContinuesUntilAllCompleteBlocksAreDrained() {
        let queue = RemotePCMQueue()
        queue.append(Data(repeating: 0, count: RemotePCM.byteCount * 5 + 2))
        XCTAssertEqual(queue.takeTimed().count, 3)
        XCTAssertTrue(queue.hasBlock)
        XCTAssertEqual(queue.takeTimed().count, 2)
        XCTAssertFalse(queue.hasBlock)
    }

    func testCaptureQueueKeepsNewestCompleteBlocksAndPartialTail() {
        let queue = RemotePCMQueue(capacity: 2)
        let a = Data(repeating: 1, count: RemotePCM.byteCount)
        let b = Data(repeating: 2, count: RemotePCM.byteCount)
        let c = Data(repeating: 3, count: RemotePCM.byteCount)
        queue.append(a + b + c + a.prefix(2))
        XCTAssertEqual(queue.takeTimed().map { $0.1 }, [b, c])
        XCTAssertTrue(queue.takeTimed().map { $0.1 }.isEmpty)
        queue.append(Data(a.dropFirst(2)))
        XCTAssertEqual(queue.takeTimed().map { $0.1 }, [a])
    }

    func testLargeCaptureBufferKeepsLeadingSamplesAndJoinsPartialTail() {
        let queue = RemotePCMQueue()
        let first = Array(repeating: Float(1), count: RemotePCM.samplesPerBlock)
        let second = Array(repeating: Float(0), count: RemotePCM.samplesPerBlock)
        let third = Array(repeating: Float(-1), count: RemotePCM.samplesPerBlock)
        let split = 64
        (first + second + third.prefix(split)).withUnsafeBufferPointer { queue.append(samples: $0) }
        XCTAssertEqual(queue.takeTimed().map { $0.1 }, [
            Data((0 ..< RemotePCM.samplesPerBlock).flatMap { _ in [UInt8(0xff), 0x7f] }),
            Data(repeating: 0, count: RemotePCM.byteCount),
        ])
        XCTAssertTrue(queue.takeTimed().map { $0.1 }.isEmpty)
        Array(third.dropFirst(split)).withUnsafeBufferPointer { queue.append(samples: $0) }
        XCTAssertEqual(queue.takeTimed().map { $0.1 }, [Data((0 ..< RemotePCM.samplesPerBlock).flatMap { _ in [UInt8(0x01), 0x80] })])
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
        XCTAssertEqual(queue.takeTimed().map { $0.1 }, [expected])
    }

    func testPlaybackInboxCoalescesAndRetainsStopBeforeNewAudio() {
        let inbox = RemoteAudioInbox()
        let a = Data(repeating: 1, count: RemotePCM.byteCount)
        let b = Data(repeating: 2, count: RemotePCM.byteCount)
        let c = Data(repeating: 3, count: RemotePCM.byteCount)
        let d = Data(repeating: 4, count: RemotePCM.byteCount)
        XCTAssertTrue(inbox.append(instance: 1, packet: .pcm(a, deadline: 0)))
        XCTAssertFalse(inbox.append(instance: 1, packet: .stop))
        XCTAssertFalse(inbox.append(instance: 1, packet: .pcm(a, deadline: 0)))
        XCTAssertFalse(inbox.append(instance: 1, packet: .pcm(b, deadline: 0)))
        XCTAssertFalse(inbox.append(instance: 1, packet: .pcm(c, deadline: 0)))
        XCTAssertFalse(inbox.append(instance: 1, packet: .pcm(d, deadline: 0)))
        let packets = inbox.drain()[1] ?? []
        XCTAssertEqual(packets.count, 5)
        guard case .stop = packets.first, case .pcm(let second, _) = packets[1], case .pcm(let last, _) = packets.last else {
            return XCTFail("Expected stop followed by queued stereo packets")
        }
        XCTAssertEqual(second, a)
        XCTAssertEqual(last, d)
        XCTAssertTrue(inbox.append(instance: 1, packet: .pcm(a, deadline: 0)))
        inbox.clear()
        XCTAssertTrue(inbox.drain().isEmpty)
    }
}
