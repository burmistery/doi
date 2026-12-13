import XCTest
@testable import SteadCore

/// Доказательство работы гейта, а не тест продукта.
/// Падает намеренно: PR с этим файлом открывается, чтобы показать, что ruleset
/// «gitflow» не даёт смержить его в develop без зелёных проверок.
/// Ветка test/gate-proof после доказательства удаляется.
final class GateProofTests: XCTestCase {
    func testGateBlocksRedChecks() {
        XCTFail("этот тест падает намеренно: доказательство PR-гейта")
    }
}
