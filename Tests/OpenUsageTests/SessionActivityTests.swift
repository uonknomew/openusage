import Foundation
import Testing
@testable import OpenUsage

private func line(_ o: [String: Any]) -> Data { try! JSONSerialization.data(withJSONObject: o) }
private func user(_ text: String) -> Data { line(["type": "user", "message": ["role": "user", "content": text]]) }
private func assistant(_ id: String, _ blocks: [[String: Any]], stop: String? = nil) -> Data {
    var m: [String: Any] = ["id": id, "role": "assistant", "content": blocks]
    if let stop { m["stop_reason"] = stop }
    return line(["type": "assistant", "message": m])
}
private func result(_ id: String, endTurn: Bool = false) -> Data {
    var o: [String: Any] = ["type": "user", "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": id]]]]
    if endTurn { o["mcpMeta"] = ["_meta": ["claude/endTurn": true]] }
    return line(o)
}

@Suite("Session activity from transcripts")
struct SessionActivityTests {
    @Test func stages() {
        #expect(SessionActivity.parse([user("hi")]).stage == .thinking)
        let tool = [user("hi"), assistant("m1", [["type": "tool_use", "id": "t1", "name": "Bash"]], stop: "tool_use")]
        #expect(SessionActivity.parse(tool).label == "Running a command")
        #expect(SessionActivity.parse(tool + [result("t1")]).stage == .thinking)
        let agents = [user("hi"), assistant("m1", [["type": "tool_use", "id": "a", "name": "Agent"], ["type": "tool_use", "id": "b", "name": "Agent"]])]
        #expect(SessionActivity.parse(agents).label == "2 subagents running")
        #expect(SessionActivity.toolLabel("mcp__photoshop__photoshop_get_state") == "Using photoshop get state")
    }

    @Test func questionAtTheEndAwaitsReply() {
        let asked = [user("hi"), assistant("m1", [["type": "text", "text": "Done the first part.\n\nWant me to do the rest?"]], stop: "end_turn")]
        #expect(SessionActivity.parse(asked).awaitsReply)
        let told = [user("hi"), assistant("m1", [["type": "text", "text": "Is it fast? Yes.\n\nAll done."]], stop: "end_turn")]
        #expect(!SessionActivity.parse(told).awaitsReply)
        #expect(SessionActivity.endsWithQuestion("Sedí popis, nebo ho mám upravit? Pošli taky odkaz."))
        #expect(SessionActivity.endsWithQuestion("**iMessage joke:** still waiting on who to send it to. Nothing has been sent."))
        #expect(!SessionActivity.endsWithQuestion("See `a?b` and https://x.com/?q=1 for details."))
        // A question earlier in the turn, before more tool work, does not count.
        let earlier = [user("hi"), assistant("m1", [["type": "text", "text": "Which one?"], ["type": "tool_use", "id": "t", "name": "Read"]]),
                       result("t"), assistant("m2", [["type": "text", "text": "Finished."]], stop: "end_turn")]
        #expect(!SessionActivity.parse(earlier).awaitsReply)
        // A new prompt resets the turn.
        #expect(!SessionActivity.parse(asked + [user("yes")]).awaitsReply)
    }

    @Test func nextStepBoxAwaitsReply() {
        let box = [user("hi"), assistant("m1", [["type": "tool_use", "id": "w", "name": "mcp__ccd_session__wrap_up"]]), result("w", endTurn: true)]
        #expect(SessionActivity.parse(box).awaitsReply)
    }

    @Test func doneTurnThatAskedIsNotDone() {
        var s = AgentProgressReader.Session(); s.done = true
        #expect(AgentProgressReader.state(s, SessionActivity(stage: nil, awaitsReply: true)) == (.needsYou, "Waiting for your reply"))
        #expect(AgentProgressReader.state(s, SessionActivity(stage: nil, awaitsReply: false)) == (.done, "Done"))
        var b = AgentProgressReader.Session(); b.background = true
        #expect(AgentProgressReader.state(b, nil) == (.working, "Waiting for background work"))
        var q = AgentProgressReader.Session(); q.attention = true; q.attentionKind = "input"
        #expect(AgentProgressReader.state(q, nil) == (.needsYou, "Reply needed"))
    }
}

@Suite("Usage limit reset time")
struct LimitResetTests {
    @Test func parsesResetTimes() {
        var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "America/New_York")!
        let stop = cal.date(from: DateComponents(year: 2026, month: 12, day: 4, hour: 22, minute: 15))!
        let a = LimitReset.date(from: "You've hit your 5-hour limit · resets 3am (America/New_York)", after: stop)!
        #expect(cal.dateComponents([.day, .hour, .minute], from: a) == DateComponents(day: 5, hour: 3, minute: 0))
        let b = LimitReset.date(from: "You've hit your 5-hour limit · resets 11:40pm (America/New_York)", after: stop)!
        #expect(cal.dateComponents([.day, .hour, .minute], from: b) == DateComponents(day: 4, hour: 23, minute: 40))
        let c = LimitReset.date(from: "You've hit your weekly limit · resets Dec 8, 9am (America/New_York)", after: stop)!
        #expect(cal.dateComponents([.month, .day, .hour], from: c) == DateComponents(month: 12, day: 8, hour: 9))
    }
}

@Suite("Easter-egg sounds")
struct EasterEggTests {
    @Test func rareAndOnlyFromTheFolder() {
        #expect(SessionSound.easterEgg(roll: 0.5) == nil)
        if let egg = SessionSound.easterEgg(roll: 0) { #expect(egg.hasPrefix(SessionSound.eggFolder.path)) }
    }
}
