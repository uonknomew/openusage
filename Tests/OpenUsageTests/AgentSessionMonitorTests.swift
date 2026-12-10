import AppKit
import Foundation
import Testing
@testable import OpenUsage

@MainActor
private final class RecordingPlayer: SessionSoundPlaying {
    var played: [String] = []
    func play(_ name: String) { played.append(name) }
}

private func request(_ sid: String, prompt: String = "p1", desktop: String? = nil, phase: AgentRequest.Phase,
                     updated: Date = Date(timeIntervalSince1970: 1_000), focused: Date? = nil) -> AgentRequest {
    AgentRequest(id: sid, desktopID: desktop ?? "local_\(sid)", promptID: prompt, title: "T \(sid)", project: "", percent: nil,
                 phase: phase, updatedAt: updated, startedAt: updated, remaining: nil, lastFocusedAt: focused)
}

@Suite("Agent session sounds and seen-clearing")
struct AgentSessionMonitorTests {
    @Test func firstSnapshotIsSilent() {
        var t = SessionEventTracker()
        #expect(t.events(in: [request("a", phase: .done), request("b", phase: .needsYou)]).isEmpty)
    }

    @Test func soundsOnFinishAndNeedsYouOnly() {
        var t = SessionEventTracker()
        let now = Date()
        _ = t.events(in: [request("a", phase: .working), request("b", phase: .working)], now: now)
        #expect(t.events(in: [request("a", phase: .working), request("b", phase: .working)], now: now).isEmpty)
        let ev = t.events(in: [request("a", phase: .done), request("b", phase: .needsYou)], now: now.addingTimeInterval(1))
        #expect(ev.map(\.id).sorted() == ["a", "b"])
        // Same phase again: no repeat.
        #expect(t.events(in: [request("a", phase: .done), request("b", phase: .needsYou)], now: now.addingTimeInterval(20)).isEmpty)
    }

    @Test func flickerWithinFourSecondsPlaysOnce() {
        var t = SessionEventTracker()
        let now = Date()
        _ = t.events(in: [request("a", phase: .working)], now: now)
        #expect(t.events(in: [request("a", phase: .needsYou)], now: now.addingTimeInterval(1)).count == 1)
        _ = t.events(in: [request("a", phase: .working)], now: now.addingTimeInterval(2))
        #expect(t.events(in: [request("a", phase: .needsYou)], now: now.addingTimeInterval(3)).isEmpty)
        _ = t.events(in: [request("a", phase: .working)], now: now.addingTimeInterval(10))
        #expect(t.events(in: [request("a", phase: .needsYou)], now: now.addingTimeInterval(11)).count == 1)
    }

    @Test func newPromptFinishingBetweenPollsStillSounds() {
        var t = SessionEventTracker()
        _ = t.events(in: [request("a", prompt: "p1", phase: .done)])
        #expect(t.events(in: [request("a", prompt: "p2", phase: .done)], now: Date().addingTimeInterval(10)).count == 1)
    }

    @Test func oneSoundForEverySession() {
        let d = UserDefaults(suiteName: "AgentSessionMonitorTests.\(UUID().uuidString)")!
        #expect(SessionSound.resolved(defaults: d) != nil)
        d.set("Purr", forKey: SessionSound.storeKey)
        #expect(SessionSound.resolved(defaults: d) == "Purr")
        d.set(SessionSound.none, forKey: SessionSound.storeKey)
        #expect(SessionSound.resolved(defaults: d) == nil)
        #expect(NSSound(named: NSSound.Name(SessionSound.defaultName)) != nil)
    }

    @Test func seenRule() {
        let done = Date(timeIntervalSince1970: 1_000)
        // Focused after it finished, by any route: seen.
        #expect(SessionSeenRule.isSeen(request("a", phase: .done, updated: done, focused: done.addingTimeInterval(5)),
                                       claudeIsFrontmost: false, onScreenDesktopID: nil))
        // Focused only before it finished, and Claude not in front: not seen.
        #expect(!SessionSeenRule.isSeen(request("a", phase: .done, updated: done, focused: done.addingTimeInterval(-5)),
                                        claudeIsFrontmost: false, onScreenDesktopID: "local_a"))
        // On screen in the frontmost Claude window when it finished (or later): seen.
        #expect(SessionSeenRule.isSeen(request("a", phase: .done, updated: done, focused: done.addingTimeInterval(-5)),
                                       claudeIsFrontmost: true, onScreenDesktopID: "local_a"))
        // Claude in front but showing another session: not seen.
        #expect(!SessionSeenRule.isSeen(request("a", phase: .done, updated: done), claudeIsFrontmost: true, onScreenDesktopID: "local_b"))
        // Only finished entries are cleared.
        #expect(!SessionSeenRule.isSeen(request("a", phase: .needsYou, updated: done, focused: done.addingTimeInterval(5)),
                                        claudeIsFrontmost: true, onScreenDesktopID: "local_a"))
    }

    @MainActor @Test func monitorPlaysChosenSoundAndClearsSeen() {
        let m = AgentSessionMonitor()
        let player = RecordingPlayer()
        m.player = player
        let sid = "test-\(UUID().uuidString)"
        let t0 = Date()
        m.apply([request(sid, phase: .working, updated: t0)], onScreen: nil, claudeIsFrontmost: false)
        m.apply([request(sid, phase: .done, updated: t0)], onScreen: nil, claudeIsFrontmost: false)
        #expect(player.played.count == 1)
        #expect(m.requests.count == 1)
        // The user opens the session in Claude (any route): its lastFocusedAt moves past the finish time.
        m.apply([request(sid, phase: .done, updated: t0, focused: t0.addingTimeInterval(3))], onScreen: nil, claudeIsFrontmost: false)
        #expect(m.requests.isEmpty)
        #expect(AgentSessionMonitor.dismissed.contains(sid + "/p1"))
        #expect(player.played.count == 1)
    }

    @Test func directoryReadsLastFocusedAtAndRescansOnlyChangedFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ccs-\(UUID().uuidString)")
        let dir = root.appendingPathComponent("acct/org")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let saved = DesktopSessionDirectory.root
        DesktopSessionDirectory.root = root
        defer { DesktopSessionDirectory.root = saved; DesktopSessionDirectory.invalidate() }
        func write(_ focused: Double) throws {
            let json: [String: Any] = ["sessionId": "local_1", "cliSessionId": "cli-1", "title": "One", "lastFocusedAt": focused]
            try JSONSerialization.data(withJSONObject: json).write(to: dir.appendingPathComponent("local_1.json"))
        }
        try write(1_000_000)
        DesktopSessionDirectory.invalidate()
        #expect(DesktopSessionDirectory.entry(forCLISession: "cli-1")?.lastFocusedAt == Date(timeIntervalSince1970: 1_000))
        try write(2_000_000)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)],
                                              ofItemAtPath: dir.appendingPathComponent("local_1.json").path)
        DesktopSessionDirectory.invalidate()
        #expect(DesktopSessionDirectory.entry(forCLISession: "cli-1")?.lastFocusedAt == Date(timeIntervalSince1970: 2_000))
        #expect(DesktopSessionDirectory.mostRecentlyFocused()?.desktopID == "local_1")
        // Jobs may name the app's id or the CLI session id; only a session the app has gets opened.
        for id in ["local_1", "cli-1", "local_cli-1"] { #expect(DesktopSessionDirectory.desktopID(matching: id) == "local_1") }
        #expect(DesktopSessionDirectory.desktopID(matching: "local_gone") == nil)
    }
}
