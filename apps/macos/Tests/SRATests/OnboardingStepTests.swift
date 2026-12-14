import XCTest
@testable import SRA

final class OnboardingStepTests: XCTestCase {
    func testSavedStepResumesIfAvailableForCurrentRole() {
        let savedStep = OnboardingStep(rawValue: OnboardingStep.sharing.rawValue)
        XCTAssertEqual(savedStep?.resumed(for: .host), .sharing)
        XCTAssertEqual(savedStep?.resumed(for: .client), .permissions)
        XCTAssertEqual(OnboardingStep.steps(for: .client), [.welcome, .role, .permissions])
    }
}
