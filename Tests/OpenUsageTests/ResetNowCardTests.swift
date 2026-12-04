import XCTest
@testable import OpenUsage

@MainActor
final class ResetNowCardTests: XCTestCase {
    private func line(count: Double, expiries: [Date]) -> MetricLine {
        .values(label: "Rate Limit Resets", values: [MetricValue(number: count, kind: .count, label: "available")], expiriesAt: expiries)
    }

    func testPicksSoonestExpiryAndHidesWhenNothingToSpend() {
        let soon = Date(timeIntervalSince1970: 1_000), later = Date(timeIntervalSince1970: 2_000)
        XCTAssertEqual(ResetNowCard.item(id: "claude", name: "Claude", lines: [line(count: 2, expiries: [later, soon])])?.expiry, soon)
        XCTAssertNil(ResetNowCard.item(id: "codex", name: "Codex", lines: [line(count: 0, expiries: [])]))
        XCTAssertNil(ResetNowCard.item(id: "codex", name: "Codex", lines: [line(count: 1, expiries: [])]))
    }

    func testUnlocksOnlyWhenALimitIsUsedUp() {
        let now = Date(timeIntervalSince1970: 500)
        func hit(_ label: String, _ used: Double, resetsAt: Double = 900) -> String? {
            let usage = MetricLine.progress(label: label, used: used, limit: 100, format: .percent,
                                            resetsAt: Date(timeIntervalSince1970: resetsAt))
            let lines = [usage, line(count: 1, expiries: [Date(timeIntervalSince1970: 1_000)])]
            return ResetNowCard.item(id: "claude", name: "Claude", lines: lines, now: now)?.hit
        }
        XCTAssertNil(hit("Session", 99))
        XCTAssertEqual(hit("Session", 100), "Session")
        XCTAssertEqual(hit("Weekly", 100), "Weekly")
        XCTAssertNil(hit("Fable", 100))
        XCTAssertNil(hit("Session", 100, resetsAt: 400))
    }

    func testOnlySuccessReadsAsSuccess() {
        XCTAssertTrue(ResetNowCard.message(for: .success, name: "Claude").ok)
        for outcome: ResetClaimOutcome in [.nothingToReset, .noCredit, .unconfirmed, .unavailableNow(until: nil), .failed] {
            XCTAssertFalse(ResetNowCard.message(for: outcome, name: "Claude").ok)
        }
    }
}
