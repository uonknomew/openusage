import XCTest
@testable import OpenUsage

final class QuotaExhaustionTrackerTests: XCTestCase {
    private let reset = Date(timeIntervalSince1970: 1_800_000_000)

    private func quota(_ used: Double, _ reset: Date? = nil, label: String = "Session") -> MetricLine {
        .progress(label: label, used: used, limit: 100, format: .percent, resetsAt: reset)
    }

    func testFreshExhaustionFiresOnceWithoutRoundingOrJitter() {
        var tracker = QuotaExhaustionTracker()
        XCTAssertFalse(tracker.record(providerID: "claude", lines: [quota(99.9, reset)], uptime: 1))
        XCTAssertTrue(tracker.record(providerID: "claude", lines: [quota(100, reset)], uptime: 2))
        XCTAssertFalse(tracker.record(providerID: "claude", lines: [quota(100, reset)], uptime: 8))
        let jitter = reset.addingTimeInterval(0.5)
        XCTAssertFalse(tracker.record(providerID: "claude", lines: [quota(99.9, jitter)], uptime: 9))
        XCTAssertFalse(tracker.record(providerID: "claude", lines: [quota(100, jitter)], uptime: 10))
        let next = reset.addingTimeInterval(3600)
        XCTAssertFalse(tracker.record(providerID: "claude", lines: [quota(10, next)], uptime: 11))
        XCTAssertTrue(tracker.record(providerID: "claude", lines: [quota(101, next)], uptime: 12))
    }

    func testInitiallyExhaustedDoesNotPlayAndMissingDataDoesNotChangeBaseline() {
        var tracker = QuotaExhaustionTracker()
        XCTAssertFalse(tracker.record(providerID: "claude", lines: [quota(100, reset)], uptime: 1))
        XCTAssertFalse(tracker.record(providerID: "claude", lines: [], uptime: 2))
        XCTAssertFalse(tracker.record(providerID: "claude", lines: [quota(100, reset)], uptime: 3))
    }

    func testCoalescesNearSimultaneousProvidersAndDoesNotReplay() {
        var tracker = QuotaExhaustionTracker()
        XCTAssertFalse(tracker.record(providerID: "claude", lines: [quota(80), quota(98, label: "Week")], uptime: 1))
        XCTAssertFalse(tracker.record(providerID: "codex", lines: [quota(80)], uptime: 2))
        XCTAssertTrue(tracker.record(providerID: "claude", lines: [quota(100), quota(100, label: "Week")], uptime: 3))
        XCTAssertFalse(tracker.record(providerID: "codex", lines: [quota(100)], uptime: 4))
        XCTAssertFalse(tracker.record(providerID: "codex", lines: [quota(100)], uptime: 10))
        XCTAssertFalse(tracker.record(providerID: "codex", lines: [quota(75)], uptime: 11))
        XCTAssertTrue(tracker.record(providerID: "codex", lines: [quota(100)], uptime: 12))
    }
}
