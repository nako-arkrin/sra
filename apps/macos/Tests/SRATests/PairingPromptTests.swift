import XCTest
@testable import SRA

final class PairingPromptTests: XCTestCase {
    func testCountdownRoundsUpUntilDeadlineAndNeverBecomesNegative() {
        let start = ContinuousClock.now
        let prompt = PairingPrompt(id: 1, peer: "peer", device: "Mac", code: "000123", host: true,
                                   deadline: start.advanced(by: PairingPrompt.lifetime))
        XCTAssertEqual(prompt.secondsRemaining(at: start), 30)
        XCTAssertEqual(prompt.secondsRemaining(at: start.advanced(by: .milliseconds(29_999))), 1)
        XCTAssertEqual(prompt.secondsRemaining(at: prompt.deadline), 0)
        XCTAssertEqual(prompt.secondsRemaining(at: start.advanced(by: .seconds(31))), 0)
    }
}
