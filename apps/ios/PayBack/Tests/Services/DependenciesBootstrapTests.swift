import XCTest
@testable import PayBack

final class DependenciesBootstrapTests: XCTestCase {
    /// Run this selector in a fresh test host to cover reset before any singleton reader.
    func testResetBeforeFirstSharedAccessDoesNotDeadlock() async {
        let finished = expectation(description: "Cold dependency reset completes")
        DispatchQueue.global().async {
            Dependencies.reset()
            finished.fulfill()
        }
        await fulfillment(of: [finished], timeout: 3)
    }
}
