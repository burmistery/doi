import XCTest
@testable import SteadCore

final class ResetStatusTests: XCTestCase {
    func testResetEndsStoppedAndAsksToReopen() {
        let status = EngineStatus.afterReset()
        XCTAssertEqual(status.phase, .idle)
        XCTAssertEqual(status.indicator, .idle)
        XCTAssertFalse(status.isBusy)
        XCTAssertTrue(status.detail.contains("откройте"))
    }
}
